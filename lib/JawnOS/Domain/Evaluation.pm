#!/usr/bin/perl
package subs;

# Evaluation: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Socket ();   # resolve a media host before fetching it
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $device;
our $log;
our $minion;
our $say_quiet;
# The schedule a scope now has, as Minion lists it. The configure page asks per
# app, so the answer is memoised for a few seconds: one query serves a page of
# apps instead of one per app. arrange() calls this right after a write, so the
# memo is short enough that a just-made change is seen on the next repaint.
our %schedule_memo;

# The event and condition read needs a longer memory than the 30-day daily
# correlation: a pair that only appears once a month still needs enough
# occurrences to stand out. A scope may narrow it, but never below 30 days or
# beyond a year.
sub evaluation_evidence_days {
	my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'evaluation_evidence_days', device => 'all' }) };
	$v = 180 unless defined $v && $v =~ /^\d+$/;
	$v = 30 if $v < 30;
	$v = 365 if $v > 365;
	return $v + 0;
}

# The evidence a scope has already seen, keyed by kind/app/measure. The briefing
# carries the same list, so a run does not open the history twice; a caller
# without a briefing (the backfill, a probe) asks the history directly.
my $standing_index = sub {
	my ($app, $briefing) = @_;
	my $rows = (ref $briefing eq 'HASH' && ref $briefing->{'standing'} eq 'ARRAY')
		? $briefing->{'standing'}
		: eval { &subs::evaluation_history_standing($app, { runs => 30 }) } || [];
	my %by;
	foreach my $s ( @{$rows} ) {
		next unless ref $s eq 'HASH';
		$by{ join "\t", ($s->{'kind'} // ''), ($s->{'app'} // ''), ($s->{'measure'} // '') } = $s;
	}
	return \%by;
};

# The evaluation may name one relationship it is sure of. This checks the
# naming against what the briefing actually showed - the pair must be there,
# strong and not a daily habit - and then writes it the way the relational app
# itself does: the uuid goes into both apps' sc_ lists, filed under what the
# other app is (its pos, or its mab). A wrong link mislabels an app, so every
# check here is a gate, not a suggestion.
sub evaluation_linker {
	my ($app, $other, $briefing) = @_;
	return undef if !$other || $other eq $app;
	my $evidence;
	foreach my $entry ( @{ $briefing->{'related'} || [] } ) {
		next unless $entry->{'app'} eq $other;
		my $c = $entry->{'correlation'} || {};
		next if $c->{'habit'};
		next unless defined $c->{'r'} && abs($c->{'r'}) >= 0.8;
		$evidence = { kind => 'related', r => $c->{'r'} };
		last;
	}
	unless ($evidence) {
		foreach my $entry ( @{ $briefing->{'around'} || [] } ) {
			next unless $entry->{'app'} eq $other || $entry->{'vs_app'} eq $other;
			next if $entry->{'habit'};
			if (defined $entry->{'r'} && abs($entry->{'r'}) >= 0.8) {
				$evidence = { kind => 'around', r => $entry->{'r'} };
				last;
			}
			if (($entry->{'lift'} || 0) >= 3 && ($entry->{'hits'} || 0) >= 5) {
				$evidence = { kind => 'around', lift => $entry->{'lift'}, hits => $entry->{'hits'} };
				last;
			}
		}
	}
	return { app => $other, skipped => 'the pair was not certain in the briefing' } unless $evidence;
	# One report is not a relationship. The pair must already have stood in the
	# stored history, and for at least a week, before the model's naming files it.
	my $standing = $standing_index->($app, $briefing);
	my $seen = $standing->{ join "\t", $evidence->{'kind'}, $other, '' };
	return { app => $other, skipped => 'the pair has not persisted across reports' }
		unless $seen && ($seen->{'seen'} // 0) >= 2
			&& ($seen->{'first_seen'} // 0) <= &subs::rightNow() - 7 * 86400000;
	my $rel = &evaluation_relate($app, $other);
	$rel->{'r'} = $evidence->{'r'} if $rel && !$rel->{'skipped'} && defined $evidence->{'r'};
	return $rel;
}

# File one relationship, by hand or by the house's own notice: the two apps are
# joined under each other's construct (sc_), which is what the relational window
# shows and what the evaluation reads back as a link. Idempotent, and it drops
# the two buckets from the relational cache so the window redraws them.
sub evaluation_relate {
	my ($app, $other) = @_;
	return undef if !$other || $other eq $app;
	my $mine = &subs::settings_grabber({ app => $app, benign => 1 });
	my $theirs = &subs::settings_grabber({ app => $other, benign => 1 });
	my $my_construct = $mine->{'pos'} || $mine->{'mab'};
	my $their_construct = $theirs->{'pos'} || $theirs->{'mab'};
	return { app => $other, skipped => 'one of them has no construct to file under' }
		unless $my_construct && $their_construct && $mine->{'uuid'} && $theirs->{'uuid'};
	my $sc = eval { return decode_json($mine->{ 'sc_' . $their_construct }) } || [];
	return { app => $other, skipped => 'already related' }
		if grep { $_ eq $theirs->{'uuid'} } @{$sc};
	push @{$sc}, $theirs->{'uuid'};
	@{$sc} = grep { $_ ne 'all' } @{$sc};
	my $bc = eval { return decode_json($theirs->{ 'sc_' . $my_construct }) } || [];
	push @{$bc}, $mine->{'uuid'} unless grep { $_ eq $mine->{'uuid'} } @{$bc};
	@{$bc} = grep { $_ ne 'all' } @{$bc};
	&subs::setting_setter({ app => $app, setting => 'sc_' . $their_construct, value => encode_json($sc) });
	&subs::setting_setter({ app => $other, setting => 'sc_' . $my_construct, value => encode_json($bc) });
	return { app => $other, construct => $their_construct, their_construct => $my_construct };
}

# Assemble the relationships the house is sure enough of, without a hand on each:
# the event scan's strongest neighbours of one app are filed straight away, so
# drawing them is the exception rather than the rule. The bar is high (a strong
# lift over chance, seen often) and an already-related pair is skipped, so a run
# only ever adds and never churns.
sub evaluation_autolink {
	my ($app, $since, $cap, $candidates) = @_;
	return [] unless $app && $app ne '__president';
	$cap ||= 8;
	$since ||= &subs::rightNow() - &evaluation_evidence_days() * 86400000;
	$candidates ||= &subs::evaluation_context_scan($app, $since, 30 * 60000, 16);
	my $standing = $standing_index->($app);
	my $now = &subs::rightNow();
	my @filed;
	foreach my $entry ( @{$candidates} ) {
		last if scalar @filed >= $cap;
		next unless ($entry->{'lift'} + 0) >= 3 && ($entry->{'hits'} + 0) >= 5;
		# The event scan is a current read; the history is what says it keeps
		# happening. Two reports over at least a week, or it stays a watch item.
		my $seen = $standing->{ join "\t", 'around', $entry->{'app'}, '' };
		next unless $seen && ($seen->{'seen'} // 0) >= 2
			&& ($seen->{'first_seen'} // 0) <= $now - 7 * 86400000;
		my $rel = &evaluation_relate($app, $entry->{'app'});
		next if !$rel || $rel->{'skipped'};
		$rel->{'lift'} = $entry->{'lift'};
		$rel->{'hits'} = $entry->{'hits'};
		push @filed, $rel;
	}
	return \@filed;
}

# The relational window reads the settings rows directly; a change to either end
# of a relationship is already in those rows when the next board is built.

# Undo a relationship, both ways, whoever made it. Symmetric with
# evaluation_relate so a link the house filed and one drawn by hand are taken
# apart the same way.
sub evaluation_unrelate {
	my ($app, $other) = @_;
	return { app => $other, skipped => 'nothing to undo' } if !$other || $other eq $app;
	my $mine = &subs::settings_grabber({ app => $app, benign => 1 });
	my $theirs = &subs::settings_grabber({ app => $other, benign => 1 });
	my $my_construct = $mine->{'pos'} || $mine->{'mab'};
	my $their_construct = $theirs->{'pos'} || $theirs->{'mab'};
	return { app => $other, skipped => 'one of them has no construct' }
		unless $my_construct && $their_construct && $mine->{'uuid'} && $theirs->{'uuid'};
	my $sc = eval { return decode_json($mine->{ 'sc_' . $their_construct }) } || [];
	my $bc = eval { return decode_json($theirs->{ 'sc_' . $my_construct }) } || [];
	return { app => $other, skipped => 'not related' }
		unless grep { $_ eq $theirs->{'uuid'} } @{$sc} or grep { $_ eq $mine->{'uuid'} } @{$bc};
	@{$sc} = grep { $_ ne $theirs->{'uuid'} } @{$sc};
	@{$bc} = grep { $_ ne $mine->{'uuid'} } @{$bc};
	&subs::setting_setter({ app => $app, setting => 'sc_' . $their_construct, value => encode_json($sc) });
	&subs::setting_setter({ app => $other, setting => 'sc_' . $my_construct, value => encode_json($bc) });
	return { app => $other, removed => 1 };
}

# Take the relationships back that no longer hold up, whoever drew them: for
# each app this one is related to, keep it only if the house can still see why -
# the event scan still puts it nearby, or a condition it runs under is still
# tied to the app - and drop the rest. Nothing is judged until the app has run
# enough to be read, and only a few go in a run, so a link is removed when it
# has truly gone quiet and not on a single thin night.
sub evaluation_prune {
	my ($app, $since, $cap) = @_;
	return [] unless $app && $app ne '__president';
	$cap ||= 4;
	$since ||= &subs::rightNow() - &evaluation_evidence_days() * 86400000;
	my $count = &subs::db_query('select count(*) as n from appointments where app = ? and cast(timestamp as integer) >= ?', $app, $since)->hashes->[0]->{'n'} + 0;
	return [] if $count < 10;
	my $mine = &subs::settings_grabber({ app => $app, benign => 1 });
	my @related;
	foreach my $key ( grep { /^sc_/ } keys %{$mine} ) {
		my $uuids = eval { return decode_json $mine->{$key} } || [];
		foreach my $u ( @{$uuids} ) {
			next if !$u || $u eq 'all';
			my $s = &subs::settings_grabber({ uuid => $u });
			push @related, $s->{'app'} if $s->{'app'};
		}
	}
	return [] unless scalar @related;
	my %lift = map { $_->{'app'} => ($_->{'lift'} + 0) } @{ &subs::evaluation_context_scan($app, $since, 30 * 60000, 24) };
	my %cond = map { $_->{'app'} => 1 } grep { abs($_->{'z'}) >= 1.5 && (($_->{'confidence'} // '') ne 'around') } @{ &subs::evaluation_conditions($app, $since, 24) };
	my $standing = $standing_index->($app);
	my %standing_by_app;
	foreach my $s ( values %{$standing} ) {
		push @{ $standing_by_app{ $s->{'app'} } }, $s if $s->{'app'};
	}
	my $now = &subs::rightNow();
	my $cadence = &evaluation_cadence($app);
	my $interval = &evaluation_cadence_interval($cadence) || 0;
	my $recent = $interval ? 2 * $interval : 45 * 86400000;
	$recent = 45 * 86400000 if $recent < 45 * 86400000;
	my @removed;
	foreach my $other ( @related ) {
		last if scalar @removed >= $cap;
		next if ($lift{$other} // 0) >= 1.5;
		next if $cond{$other};
		# A pair the history has kept naming is not pruned on one quiet window.
		my $persisted = grep { ($_->{'seen'} // 0) >= 2 && ($_->{'last_seen'} // 0) >= $now - $recent }
			@{$standing_by_app{$other} || []};
		next if $persisted;
		my $r = &evaluation_unrelate($app, $other);
		push @removed, $other if $r && $r->{'removed'};
	}
	return \@removed;
}

# The whole-house report is a manual act: it is the widest prompt the house can
# send, so it never schedules itself. Per-app evaluations keep their cadence.
sub evaluation_manual_only {
	my ($app) = @_;
	$app = '__president' unless defined $app && length $app;
	return $app eq '__president' ? 1 : 0;
}

# the machine whose worker runs the nightly evaluations; blank means every
# machine that reconciles keeps its own queue
sub evaluation_machine {
	return &subs::setting_grabber({ app => '__president', setting => 'evaluation_machine' }) || '';
}

# The nightly evaluation is one Minion schedule per scope, named for the scope.
# The schedule is the mechanism, but it does not survive the launcher: jawn
# clears ~/.president at startup. So the wish lives in a setting too, and the
# worker restores the schedules from the settings at boot - see
# nightly_evaluation_reconcile. Minion reads cron expressions in UTC, and
# 0 7 * * * is the small hours of the house: 3am EDT, 2am EST.
sub nightly_evaluation_name {
	my ($app) = @_;
	$app = '__president' unless $app && $app ne '';
	return 'nightly_evaluation_' . $app;
}

sub nightly_evaluation_schedule {
	my ($app) = @_;
	$app = '__president' unless $app && $app ne '';
	my $now = time;
	return $schedule_memo{$app}->{'schedule'} if exists $schedule_memo{$app} && $schedule_memo{$app}->{'at'} > $now - 3;
	my $listed = eval { return &subs::minion_grabber()->list_schedules(0, 1, { names => [ &subs::nightly_evaluation_name($app) ] }) } || {};
	my $schedule = ($listed->{'schedules'} || [])->[0];
	$schedule_memo{$app} = { at => $now, schedule => $schedule };
	return $schedule;
}

# the days the nightly runs, as a comma list of cron weekdays (0 is Sunday);
# nothing picked means every night
sub nightly_evaluation_days {
	my ($app) = @_;
	$app = '__president' unless $app && $app ne '';
	my $days = &subs::setting_grabber({ app => $app, setting => 'nightly_evaluation_days' });
	# '0' is Sunday and is a value, not nothing: "|| ''" would drop it
	$days = '' unless defined $days;
	return [ grep { /^[0-6]$/ } split /\s*,\s*/, $days ];
}

# The cadence a scope runs on its own: off, hourly, daily, weekly, monthly,
# yearly, or each_run (evaluated whenever the appointment itself runs). The old
# nightly checkbox is read as daily, so a house that has not been reconfigured
# keeps its nights. The timed cadences become a cron the worker carries out;
# each_run has no schedule and rides the appointment writer instead.
sub evaluation_cadence {
	my ($app) = @_;
	$app = '__president' unless $app && $app ne '';
	my $c = &subs::setting_grabber({ app => $app, setting => 'evaluation_cadence' });
	return $c if defined $c && grep { $_ eq $c } qw/off hourly daily weekly monthly yearly each_run/;
	return 'daily' if (&subs::setting_grabber({ app => $app, setting => 'nightly_evaluation' }) || '') eq 'on';
	return 'off';
}

# A per-scope clock setting, bounded, or its fallback. The Spread button writes
# these; a house that never spread keeps the old fixed hour and name minute.
my $_clock_setting = sub {
	my ($app, $setting, $lo, $hi, $fallback) = @_;
	my $v = eval { &subs::setting_grabber({ app => $app, setting => $setting }) };
	return (defined $v && $v =~ /^\d+$/ && $v >= $lo && $v <= $hi) ? ($v + 0) : $fallback;
};

# Minion reads cron in UTC, and 0 7 * * ... is the small hours of the house
# (3am EDT, 2am EST). The days select narrows daily and weekly; nothing picked
# means every night for daily and Sunday for weekly. Each scope gets its own
# minute from its name, so the whole house does not hand the model twenty runs
# at the same instant (which is what made a nightly batch time out).
sub evaluation_schedule_cron {
	my ($app, $cadence) = @_;
	$cadence = &subs::evaluation_cadence($app) unless defined $cadence;
	return undef unless defined $cadence && $cadence ne 'off' && $cadence ne 'each_run';
	# an explicit "none" clears the daily/weekly schedule; a blank value is the
	# old wish for every night, and monthly/yearly/hourly ignore the days anyway
	my $scope = ($app && $app ne '') ? $app : '__president';
	return undef if &evaluation_manual_only($scope);
	my $days_setting = &subs::setting_grabber({ app => $scope, setting => 'nightly_evaluation_days' });
	return undef if defined $days_setting && $days_setting =~ /^\s*none\s*$/i && ($cadence eq 'daily' || $cadence eq 'weekly');
	my @days = @{ &subs::nightly_evaluation_days($app) };
	my $minute = $_clock_setting->($scope, 'evaluation_run_minute', 0, 59, undef);
	if (!defined $minute) {
		$minute = 0;
		if ($scope ne '__president') {
			$minute += ord($_) for split //, $scope;
			$minute %= 60;
		}
	}
	my $hour = $_clock_setting->($scope, 'evaluation_run_hour', 0, 23, 7);
	return "$minute * * * *" if $cadence eq 'hourly';
	return "$minute $hour * * " . (scalar @days ? join(',', @days) : '*') if $cadence eq 'daily';
	return "$minute $hour * * " . (scalar @days ? join(',', @days) : '0') if $cadence eq 'weekly';
	my $month_day = $_clock_setting->($scope, 'evaluation_month_day', 1, 28, 1);
	return "$minute $hour $month_day * *" if $cadence eq 'monthly';
	my $year_month = $_clock_setting->($scope, 'evaluation_year_month', 1, 12, 1);
	return "$minute $hour $month_day $year_month *" if $cadence eq 'yearly';
	return undef;
}

# How often a scope wants a report, in milliseconds. Zero for the cadences with
# no interval to catch up (off, each_run).
sub evaluation_cadence_interval {
	my ($cadence) = @_;
	return 3600 * 1000 if $cadence eq 'hourly';
	return 86400 * 1000 if $cadence eq 'daily';
	return 7 * 86400000 if $cadence eq 'weekly';
	return 30 * 86400000 if $cadence eq 'monthly';
	return 365 * 86400000 if $cadence eq 'yearly';
	return 0;
}

# carry out one scope's cadence: schedule its cron, or clear it (off, each_run)
sub evaluation_schedule_arrange {
	my ($app) = @_;
	$app = '__president' unless $app && $app ne '';
	my $minion = &subs::minion_grabber();
	my $name = &subs::nightly_evaluation_name($app);
	# A server or a computer keeps an automatic schedule; a phone or tablet keeps
	# none. The wish is stored wherever it was set (the cadence setting is
	# shared) and the reconcile is what turns it into a schedule; a machine that
	# used to have one loses it here.
	unless (&evaluation_auto_here()) {
		$minion->unschedule($name);
		delete $schedule_memo{$app};
		return;
	}
	my $cron = &subs::evaluation_schedule_cron($app);
	if ($cron) {
		# one retry, in case the model was only briefly unreachable
		$minion->schedule($name, $cron, 'appointment_evaluation', [ { app => $app } ], { attempts => 2 });
	}
	else {
		$minion->unschedule($name);
	}
	# a change here is a change the next read should see, not the memo
	delete $schedule_memo{$app};
}

# the controls write both halves: the setting remembers the wish, the schedule
# carries it out, and the answer reports the schedule that now exists
sub evaluation_cadence_apply {
	my ($app, $cadence) = @_;
	$app = '__president' unless $app && $app ne '';
	$cadence = 'off' unless defined $cadence && grep { $_ eq $cadence } qw/off hourly daily weekly monthly yearly each_run/;
	&subs::setting_setter({ app => $app, setting => 'evaluation_cadence', value => $cadence });
	&subs::evaluation_schedule_arrange($app);
	return &subs::nightly_evaluation_schedule($app);
}

# the old on/off checkbox, kept for anything that still speaks it
sub nightly_evaluation_apply {
	my ($app, $on) = @_;
	return &subs::evaluation_cadence_apply($app, $on ? 'daily' : 'off');
}

# Every run fires the evaluation when the scope's cadence is each_run. A Minion
# lock throttles a burst of runs to one evaluation per window (300s), so a
# morning of records does not queue a morning of model calls. Only a completed
# run counts - a one-shot ('usual') or the end of a start/stop pair ('stop') -
# and never a spawned child.
# Where an evaluation may start by itself.
#
# A run re-reads the whole history across five windows and then holds a model
# call. Measured on the phone that is seconds of gathering and minutes of one
# core once the call is under way, which is the wrong work for a handheld that
# is usually on battery. Automatic runs are a server's or a computer's work; a
# phone or tablet never starts one on its own, though any machine still runs one
# when a person presses Evaluate (that path calls evaluation_agent directly). A
# computer is included on purpose: a house whose server has a model named but
# cannot reach it (a key that was never entered, an Ollama that is not running)
# can still let a ready computer carry the night. The controls still record a
# cadence anywhere - the setting is house-wide and the reconcile is what turns
# it into a schedule.
sub evaluation_auto_here {
	my $device = &subs::device_setter() // '';
	return ($device eq 'server' || $device eq 'computer') ? 1 : 0;
}

# Address a one-off evaluation to a machine that can carry it. A phone or tablet
# may ask for a review, but the model and its key live on a server or a
# computer; this writes the same dispatched assignment the scheduled sweep
# writes, and that machine's dispatch tick turns it into a local queue job.
# Returns the owner, or '' when no ready server or computer is known.
sub evaluation_manual_assign {
	my ($key) = @_;
	$key = '' unless defined $key;
	return '' unless $key =~ /^eval:/;
	my $me = &ai_house_me();
	return '' unless length $me;
	my $now = &subs::rightNow();
	my $existing = eval { &subs::db_select('ai_jobs', undef, { job => $key })->hashes->[0] };
	if ($existing && (($existing->{'state'} || '') =~ /^(?:dispatched|running)$/)
		&& (($existing->{'at'} || 0) + 0) > $now - 15 * 60 * 1000
		&& (($existing->{'owner'} || '') ne '')) {
		return $existing->{'owner'};
	}
	my %ready = map { $_ => 1 } grep { defined $_ && length $_ } &ai_house_members(1);
	my %auto;
	foreach my $rm ( @{ &subs::db_select('remote_machines', [ 'signatorial', 'device' ], {})->hashes || [] } ) {
		my $device = $rm->{'device'} // '';
		next unless $device eq 'server' || $device eq 'computer';
		$auto{ $rm->{'signatorial'} || '' } = $device;
	}
	my $me_device = &subs::device_setter() // '';
	$auto{$me} = $me_device if $me_device eq 'server' || $me_device eq 'computer';
	my @workers = grep { $_ ne $me && $ready{$_} && $auto{$_} } sort keys %ready;
	return '' unless @workers;
	my @servers = grep { $auto{$_} eq 'server' } @workers;
	my @pool = @servers ? @servers : @workers;
	my $owner = (sort { &ai_job_rank($key, $a) <=> &ai_job_rank($key, $b) } @pool)[0];
	return '' unless defined $owner && length $owner;
	eval { &subs::db_delete('ai_jobs', { job => $key }) };
	my $ok = eval {
		&subs::db_insert('ai_jobs', {
			uuid => &ai_job_uuid($key),
			job => $key,
			owner => $owner,
			at => $now,
			state => 'dispatched',
			server_time => $now,
		});
		1;
	};
	return $ok ? $owner : '';
}

sub evaluation_run_trigger {
	my ($app, $appt) = @_;
	return unless $app && $app ne '__president';
	return unless ref $appt eq 'HASH';
	my $type = $appt->{'type'} || '';
	return unless $type eq 'usual' || $type eq 'stop';
	return if $appt->{'source_uuid'};
	return unless &evaluation_auto_here();
	return unless &subs::evaluation_cadence($app) eq 'each_run';
	my $minion = &subs::minion_grabber();
	return unless $minion->lock('evaluation_each_run_' . $app, 300);
	$minion->enqueue('appointment_evaluation' => [ { app => $app, each_run => 1 } ] => { attempts => 2 });
	return 1;
}

# The queue under ~/.president does not outlive the launcher, but the settings
# do. At boot this reads the wishes back, puts the schedules that are wanted
# back, and drops any nightly schedule the settings no longer ask for. Held in
# an eval because a boot that cannot reach the queue or the settings must not
# take the worker down with it.
sub nightly_evaluation_reconcile {
	eval {
		# Automatic evaluation is a server's or a computer's job (see
		# evaluation_auto_here). A phone or tablet keeps its queue empty of these
		# schedules, so a wake cannot hand a handheld a core for minutes; the
		# catch-up below is skipped for the same reason.
		unless (&evaluation_auto_here()) {
			my $minion = &subs::minion_grabber();
			my $listed = $minion->list_schedules(0, 1000) || {};
			foreach my $sch ( @{ $listed->{'schedules'} || [] } ) {
				next unless ($sch->{'name'} // '') =~ /^nightly_evaluation_/;
				$minion->unschedule($sch->{'name'});
			}
			return;
		}
		# Every machine that reaches here is a server or a computer. It keeps the
		# schedules.
		# every scope ever given a cadence, or the old nightly checkbox: the
		# effective cadence decides which of them wants a schedule
		my %scope;
		foreach my $setting ( qw/evaluation_cadence nightly_evaluation/ ) {
			my $rows = &subs::db_select('settings', undef, { setting => $setting, device => &subs::device_setter() })->hashes || [];
			foreach my $row ( @{$rows} ) {
				$scope{ ($row->{'app'} && $row->{'app'} ne '') ? $row->{'app'} : '__president' } = 1;
			}
		}
		my %wanted;
		foreach my $app ( keys %scope ) {
			next if &subs::evaluation_manual_only($app);
			my $cadence = &subs::evaluation_cadence($app);
			$wanted{$app} = 1 if $cadence ne 'off' && $cadence ne 'each_run';
		}
		my $listed = &subs::minion_grabber()->list_schedules(0, 1000) || {};
		my %present;
		foreach my $sch ( @{ $listed->{'schedules'} || [] } ) {
			next unless $sch->{'name'} =~ /^nightly_evaluation_/;
			$present{$sch->{'name'}} = 1;
		}
		foreach my $app ( keys %wanted ) {
			# schedule() is an upsert by name (and keeping the same expression
			# keeps the firing time), so asking for every wanted scope also
			# retunes one whose cadence changed while nobody was looking
			&subs::evaluation_schedule_arrange($app);
		}
		foreach my $name ( keys %present ) {
			my ($app) = $name =~ /^nightly_evaluation_(.*)$/;
			next if $wanted{$app};
			&subs::minion_grabber()->unschedule($name);
		}
		# The queue under ~/.president is wiped at boot, so schedule() computes
		# the next future occurrence and a run that came due while the machine was
		# asleep or restarting is never made up. A scope whose last stored report
		# is older than its cadence gets one run now, spread over a few minutes so
		# a wake does not start every scope at once. Only a machine that can reach
		# the evaluation agent queues the catch-up; an unequipped phone stays out.
		if (&subs::evaluation_agent_ready()) {
			my $catchup_minion = &subs::minion_grabber();
			my $now_ms = &subs::rightNow();
			my $boot_ms = &subs::ai_job_boot_ms();
			my $queued = 0;
			foreach my $app ( sort keys %wanted ) {
				my $cadence = &subs::evaluation_cadence($app);
				my $interval = &subs::evaluation_cadence_interval($cadence);
				next unless $interval;
				my $key = 'eval:' . $app;
				my $row = eval { &subs::db_select('ai_jobs', undef, { job => $key })->hashes->[0] };
				my $dead_own = 0;
				if ($row && (($row->{'at'} || 0) + 0) > ($now_ms - 30 * 60 * 1000)) {
					# A claim this machine left behind before the last boot is not a
					# live run; a crashed night must not block its own catch-up.
					$dead_own = $boot_ms
						&& (($row->{'owner'} // '') eq &subs::ai_house_me())
						&& (($row->{'state'} // '') eq 'running')
						&& (($row->{'at'} || 0) + 0) < $boot_ms;
					next unless $dead_own;
				}
				my $report = &subs::evaluation_report_for($app);
				my $last = ($report->{'timestamp'} || 0) + 0;
				next if $last && ($now_ms - $last) < $interval * 1.15;
				# one machine queues the catch-up: the same election the job uses,
				# so a ready phone and a ready computer do not both enqueue every scope.
				# A dead claim of our own is not a live runner, so we queue it ourselves.
				my $chosen = $dead_own ? &subs::ai_house_me() : eval { &subs::ai_job_runner($key, 10 * 60 * 1000, 1, 0) };
				next unless defined $chosen && $chosen eq &subs::ai_house_me();
				# the five-minute reconcile must not queue the same catch-up again
				# while the first one is still waiting behind the worker's delay; hold
				# the lock for the cadence (capped at six hours) so a failed run is not
				# retried every half hour
				my $lock_for = int($interval / 1000);
				$lock_for = 6 * 3600 if $lock_for > 6 * 3600;
				next unless $catchup_minion->lock('evaluation_catchup_' . $app, $lock_for);
				$catchup_minion->enqueue('appointment_evaluation' => [ { app => $app, catchup => 1 } ] => { attempts => 2, delay => 15 * $queued });
				$queued++;
			}
		}
	};
	return;
}

# The worker half of the nightly checkbox: the same agent the evaluate button
# runs, so a fresh report is in the cache before the house wakes.
sub appointment_evaluation_job {
	my ($job, $data) = @_;
	my $app = $data->{'app'} || '__president';
	# A scheduled report on a house nobody is living in is a token bill and a
	# misleading "the pace fell" headline. A run triggered by a real appointment
	# (each_run) still goes: that activity is real, wherever it happened.
	if (!$data->{'each_run'} && eval { &subs::vacation_active(&subs::rightNow()) }) {
		$job->finish({ app => $app, skipped => 'away period' });
		return;
	}
	# A job queued before this machine stopped scheduling (a restart, or a policy
	# change with one still waiting behind the worker's delay) must not run on a
	# phone or tablet.
	unless ($data->{'manual'} || &evaluation_auto_here()) {
		$job->finish({ app => $app, skipped => 'automatic evaluations run on a server or a computer' });
		return;
	}
	my $key = 'eval:' . $app;
	my $me = &ai_house_me();
	my $here = &subs::setting_grabber({ app => 'me', setting => 'my_name' }) || '';
	my $each_run = $data->{'each_run'} ? 1 : 0;
	my $dispatch_mode = 0;
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'eval_assistant' ] });
	my $model = $settings->{'eval_assistant'};
	# A machine that cannot reach the evaluation agent must not claim the night,
	# queue a dispatch, or leave a failed note: that is how a tablet with no model
	# ended up announcing an error every hour. Probe before any claim, so only a
	# working machine becomes a candidate and a capable peer is asked instead.
	unless (&subs::evaluation_agent_ready()) {
		$log->info('evaluation ' . $app . ': no reachable evaluation agent on this machine; standing down') if defined $log;
		&subs::evaluation_run_record($app, { timestamp => &subs::rightNow(), machine => $here, model => '', outcome => 'failed', note => 'no evaluation agent reachable here' }) if $data->{'manual'};
		$job->finish({ app => $app, skipped => 'no evaluation agent reachable here' });
		return;
	}
	if (!$each_run) {
		if (&ai_house_server_known()) {
			# The server is the dispatcher: a worker runs only the assignment
			# addressed to it. A partition that cannot see the server has no fresh
			# assignment and stands down, so the split house does not run twice.
			$dispatch_mode = 1;
			unless (&ai_job_dispatch_claim($key)) {
				# A retry of this machine's own crashed attempt, or a dispatcher
				# that is asleep/restarting/unequipped. The own claim is taken back
				# first; otherwise a ready worker may take the run when no live
				# assignment exists.
				if (&ai_job_own_claim($key, $me)) {
					# keep the dispatch lease: settle marks a dispatch failed
				}
				elsif (&ai_job_may_run($key, 10 * 60 * 1000, 1, 0)) {
					$dispatch_mode = 0;
				}
				else {
					$job->finish({ app => $app, skipped => 'not addressed to this machine, or already running' });
					return;
				}
			}
		}
		else {
			# no server in the house: a majority of the roster elects, and a
			# minority partition stands down rather than run the report again
			unless (&ai_house_quorum_ok(1)) {
				&subs::evaluation_run_record($app, { timestamp => &subs::rightNow(), machine => $here, model => '', outcome => 'skipped', note => 'no quorum in this partition' });
				$job->finish({ app => $app, skipped => 'no quorum for the evaluation' });
				return;
			}
			# The named machine is a preference within the quorum; the stable hash
			# spreads the rest, and a machine that goes quiet drops out.
			my $named = &subs::evaluation_machine();
			my $named_ready = length($named) && &ai_house_machine_ready($named, 1);
			if ($named && $named ne $me && $named_ready) {
				$job->finish({ app => $app, skipped => 'the chosen evaluation machine is on it' });
				return;
			}
			if ($named && $named eq $me && $named_ready) {
				&ai_job_claim($key);
			}
			elsif (!&ai_job_may_run($key, 10 * 60 * 1000, 1, 0)) {
				# the election found a live claim; if it is this machine's own
				# crashed attempt, the retry takes it back
				unless (&ai_job_own_claim($key, $me)) {
					$job->finish({ app => $app, skipped => 'another machine runs this evaluation' });
					return;
				}
			}
		}
	}
	else {
		# an each_run evaluation belongs to the appointment that ran, on the
		# machine that recorded it; it is not a scheduled dispatch
		&ai_job_claim($key);
	}
	# the claim written above stays a 'running' lease while the model works, so a
	# long report does not open the job to a second machine halfway through. The
	# run is background work: a model failure is recorded, but must not speak on
	# whichever device happened to carry it.
	local $subs::say_quiet = 1;
	my $report = &subs::evaluation_agent($app);
	# What the ledger banked under this run, when the report carries it. The keys
	# are added beside the existing ones rather than replacing them, so an older
	# entry (or a report from before the run id existed) still reads the same.
	my %spend = map { defined $report->{$_} ? ($_ => $report->{$_}) : () } qw(run tokens tokens_in tokens_out);
	if ($report->{'error'}) {
		&ai_job_settle($key, $me, $dispatch_mode, 'failed');
		&subs::evaluation_run_record($app, { timestamp => &subs::rightNow(), machine => $here, model => $model, outcome => 'failed', note => substr($report->{'error'}, 0, 120), %spend });
		$job->fail($report->{'error'});
		return;
	}
	&subs::evaluation_run_record($app, { timestamp => &subs::rightNow(), machine => $here, model => $model, outcome => 'ran', %spend });
	&ai_job_note($key);
	$job->finish({ app => $app, timestamp => $report->{'timestamp'} });
}

# Close a claim that could not be carried. A dispatched assignment is marked
# failed so the dispatcher stops addressing it and the next cadence reassigns;
# an elected run releases the row so a retry or a peer can take it.
sub ai_job_settle {
	my ($job, $me, $dispatch_mode, $state) = @_;
	return unless length($job // '');
	if ($dispatch_mode) {
		eval { &subs::db_update('ai_jobs', { state => ($state || 'failed') }, { job => $job, owner => $me }) };
	}
	else {
		eval { &subs::db_delete('ai_jobs', { job => $job, owner => $me }) };
	}
}

# A durable note of what each night did, per scope: which machine ran it, when,
# with which model, and - when the run stepped aside - why. The queue is
# per-machine and the wish is shared, so without it the only witness to a night
# that did nothing was the absence of a report.
sub evaluation_run_record {
	my ($app, $entry) = @_;
	$app = '__president' unless $app && $app ne '';
	my $log = eval { return decode_json(&subs::setting_grabber({ app => $app, setting => 'evaluation_runs' }) || '') } || [];
	unshift @{$log}, $entry;
	splice(@{$log}, 30) if scalar @{$log} > 30;
	&subs::setting_setter({ app => $app, setting => 'evaluation_runs', value => encode_json($log) });
	return $log;
}

# Text to an image: the Plat Image-generation model, and the bytes it answered
# with. Cloudflare's @cf text-to-image models run at the run/{model} endpoint and
# answer with the picture itself; any other model goes through the chat layer,
# whose image parts are collected here. Returns ($bytes, $mime, $error).
# A model's image URL is a GET proxy into whatever host it names. Only a
# public HTTPS host is fethed; a loopback, private, link-local or IPv6 literal
# is refused, and redirects are not followed for this one request.
my $ai_media_url_ok = sub {
	my ($url) = @_;
	return 0 unless defined $url && length $url;
	return 0 unless $url =~ m{\Ahttps://([^/:?#]+)}i;
	my $host = lc $1;
	$host =~ s/^\[|\]$//g;
	return 0 if $host eq '' || $host =~ /(?:\.|^)localhost\z/;
	my $private = sub {
		my ($ip) = @_;
		return 0 unless defined $ip && length $ip;
		return 1 if $ip =~ /\A127\./ || $ip eq '0.0.0.0';
		return 1 if $ip =~ /\A10\./;
		return 1 if $ip =~ /\A192\.168\./;
		return 1 if $ip =~ /\A172\.(?:1[6-9]|2\d|3[01])\./;
		return 1 if $ip =~ /\A169\.254\./;
		return 1 if $ip =~ /\A100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
		return 1 if $ip eq '::1' || $ip eq '::';
		return 1 if $ip =~ /\A(?:fe[89ab]|fc|fd)/i;
		return 1 if $ip =~ /:/;
		return 0;
	};
	return 0 if $private->($host);
	# The name is not the address. Resolve it, and refuse when any answer is a
	# private or loopback one: evil.example pointing at 127.0.0.1 is the same
	# SSRF as the literal. A resolver that fails is refused, not guessed at.
	my @ip;
	my @res = eval { Socket::getaddrinfo($host, undef, { socktype => Socket::SOCK_STREAM() }) };
	if (@res) {
		my ($err, @addrs) = @res;
		for my $addr (@addrs) {
			my (undef, $num) = eval { Socket::getnameinfo($addr->{'addr'}, Socket::NI_NUMERICHOST()) };
			push @ip, $num if defined $num && length $num;
		}
	}
	return 0 unless @ip;
	for my $ip (@ip) { return 0 if $private->($ip); }
	return 1;
};

# Outbound prompts on the direct media and speech endpoints go through the
# same house privacy policy as the chat wire. Returns ($filtered, $error).
my $ai_privacy_text = sub {
	my ($provider, $role, $text, $opt) = @_;
	return ($text, undef) unless defined $text && !ref $text && length $text;
	eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::privacy_filter_policy;
	return (undef, 'the privacy filter is unavailable') unless defined &subs::privacy_filter_policy;
	my $policy = eval { &subs::privacy_filter_policy($provider, $role, ref $opt eq 'HASH' ? $opt : {}) };
	$policy = {} unless ref $policy eq 'HASH';
	return ($text, undef) unless $policy->{'enabled'};
	my $scope = (ref $opt eq 'HASH' && defined $opt->{'privacy_scope'} && !ref $opt->{'privacy_scope'})
		? $opt->{'privacy_scope'} : undef;
	my $state = eval { &subs::privacy_filter_start($policy, $scope) };
	return (undef, 'the privacy filter could not start') unless ref $state eq 'HASH';
	my $out = eval { &subs::privacy_filter_apply($state, $text) };
	eval { &subs::privacy_filter_flush($state) };
	return (undef, 'the privacy filter failed') unless defined $out;
	return ($out, undef);
};

my $ai_model_provider_of = sub {
	my ($model) = @_;
	my $provider = eval { &subs::ai_model_provider($model) };
	return $provider if defined $provider && !ref $provider && length $provider;
	return 'cloudflare' if $model =~ /^\@cf/;
	return $1 if $model =~ /^([a-z][a-z0-9_]*):/;
	return 'ollama';
};

# The Alibaba Token Plan subscription's media endpoints. Image generation and
# editing share the multimodal-generation endpoint, video is an async job polled
# at /api/v1/tasks/{id}, and speech synthesis answers an audio URL. Each helper
# returns ($bytes, $mime, $error), the same shape as the chat-backed generators.
my $alibaba_subscription_base = 'https://token-plan.ap-southeast-1.maas.aliyuncs.com';
my $alibaba_subscription_key = sub {
	my ($settings) = @_;
	my $raw = (ref $settings eq 'HASH') ? $settings->{'alibaba_subscription_key'} : undef;
	return '' unless defined $raw && length $raw;
	my $key = eval { &subs::note_decrypter(&subs::suds_grabber(), $raw) };
	$key = $raw unless defined $key && length $key;
	return $key;
};
my $alibaba_subscription_download = sub {
	my ($ua, $url) = @_;
	return (undef, undef, 'the media URL is not a public host') unless $ai_media_url_ok->($url);
	my $old_redirects = $ua->max_redirects;
	$ua->max_redirects(0);
	my $fetch = $ua->get($url);
	$ua->max_redirects($old_redirects);
	return (undef, undef, 'could not download the media: ' . $fetch->error->{'message'}) if $fetch->error;
	my $res = $fetch->res;
	my $bytes = $res ? $res->body : undef;
	return (undef, undef, 'the media URL returned nothing') unless defined $bytes && length $bytes;
	return ($bytes, ($res->headers->content_type || ''), undef);
};
my $alibaba_subscription_media_result = sub {
	my ($ua, $body, $mime_hint) = @_;
	$body = {} unless ref $body eq 'HASH';
	# Image generation/edit: output.choices[0].message.content[0].image
	my $url = $body->{'output'}->{'choices'}->[0]->{'message'}->{'content'}->[0]->{'image'};
	# Speech synthesis: output.audio.url
	$url = $body->{'output'}->{'audio'}->{'url'} unless defined $url && length $url;
	if (defined $url && $url =~ m{^data:([^;,]+)?(?:;base64)?,(.*)$}s) {
		my ($dm, $payload) = ($1 || $mime_hint || 'application/octet-stream', $2);
		my $bytes = MIME::Base64::decode_base64($payload);
		return ($bytes, $dm, undef) if defined $bytes && length $bytes;
		return (undef, undef, 'the model returned empty media data');
	}
	return (undef, undef, 'the model answered without a media URL') unless defined $url && length $url;
	my ($bytes, $mime, $err) = $alibaba_subscription_download->($ua, $url);
	return (undef, undef, $err) if $err;
	return ($bytes, $mime || $mime_hint || '', undef);
};

sub ai_text_to_image {
	my ($data) = @_;
	my $prompt = $data->{'prompt'} || '';
	return (undef, undef, 'no prompt') unless length $prompt;
	my @key_settings = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'text_to_image_assistant', 'cloudflare_account', 'cloudflare_token', @key_settings ] });
	my $model = $data->{'model'} || $settings->{'text_to_image_assistant'};
	return (undef, undef, 'no image model is set (Configure, Plat, Image generation)') unless $model;
	my $provider = $ai_model_provider_of->($model);
	my ($safe_prompt, $pf_err) = $ai_privacy_text->($provider, 'image_generator', $prompt, {});
	return (undef, undef, $pf_err) if defined $pf_err;
	$prompt = $safe_prompt;
	if (defined $data->{'negative_prompt'} && !ref $data->{'negative_prompt'} && length $data->{'negative_prompt'}) {
		my ($safe_neg, $neg_err) = $ai_privacy_text->($provider, 'image_generator', $data->{'negative_prompt'}, {});
		return (undef, undef, $neg_err) if defined $neg_err;
		$data = { %$data, 'negative_prompt' => $safe_neg };
	}
	my $ua = Mojo::UserAgent->new(connect_timeout => 10, inactivity_timeout => 300, request_timeout => 600);
	if ($provider eq 'alibaba_subscription' && $model =~ /^(?:alibaba_subscription:)?(?:qwen-image-|wan2\.7-image)/i) {
		my $key = $alibaba_subscription_key->($settings);
		return (undef, undef, 'no Alibaba (subscription) API key is set (Configure, Plat, Provider access)') unless length $key;
		my $real = $model; $real =~ s/^alibaba_subscription://;
		my $payload = {
			model => $real,
			input => { messages => [ { role => 'user', content => [ { text => $prompt } ] } ] },
		};
		if ($data->{'width'} && $data->{'height'}) {
			$payload->{'parameters'}->{'size'} = int($data->{'width'}) . '*' . int($data->{'height'});
		}
		$payload->{'parameters'}->{'negative_prompt'} = $data->{'negative_prompt'} if $data->{'negative_prompt'};
		my $tx = $ua->post($alibaba_subscription_base . '/api/v1/services/aigc/multimodal-generation/generation' => {
			'Authorization' => 'Bearer ' . $key,
			'Content-Type'  => 'application/json',
		} => json => $payload);
		return (undef, undef, 'could not reach the image model: ' . $tx->error->{'message'}) if $tx->error;
		my $res = $tx->res;
		return (undef, undef, 'the image model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200)) unless $res->is_success;
		my $body = eval { $res->json } || {};
		my ($bytes, $mime, $err) = $alibaba_subscription_media_result->($ua, $body, 'image/png');
		return (undef, undef, $err) if $err;
		return ($bytes, $mime || 'image/png', undef);
	}
	if ($model =~ /^\@cf/) {
		my $account = $settings->{'cloudflare_account'};
		my $token = eval { &subs::note_decrypter(&subs::suds_grabber(), $settings->{'cloudflare_token'}) } || $settings->{'cloudflare_token'};
		return (undef, undef, 'no Cloudflare account is set (Configure, Plat, Provider access)') unless $account;
		return (undef, undef, 'no Cloudflare token is set (Configure, Plat, Provider access)') unless $token;
		my $url = 'https://api.cloudflare.com/client/v4/accounts/' . $account . '/ai/run/' . $model;
		my $payload = { prompt => $prompt };
		$payload->{'negative_prompt'} = $data->{'negative_prompt'} if $data->{'negative_prompt'};
		$payload->{'width'} = int($data->{'width'}) if $data->{'width'};
		$payload->{'height'} = int($data->{'height'}) if $data->{'height'};
		my $tx = $ua->post($url => {
			'Authorization' => 'Bearer ' . $token,
			'Content-Type'  => 'application/json'
		} => json => $payload);
		if ($tx->error) {
			my $detail = '';
			if (my $res = $tx->res) { $detail = ' ' . substr(($res->body || ''), 0, 300); }
			return (undef, undef, 'could not reach Cloudflare: ' . $tx->error->{'message'} . $detail);
		}
		my $res = $tx->res;
		unless ($res->is_success) {
			my $body = $res->body || '';
			if ($res->code == 402 || $body =~ /(insufficient|credit|billing|payment|balance|quota)/i) {
				&ai_bucket_mark_unavailable(&ai_model_bucket($model), $res->code . ' ' . $body);
			}
			else {
				my $retry_after = $res->headers->header('retry-after');
				my ($pause, $why) = &ai_limit_pause($res->code, $retry_after, $body);
				&ai_bucket_mark_unavailable(&ai_model_bucket($model), $res->code . ' ' . ($why || ''), $pause) if defined $pause;
			}
			return (undef, undef, 'the image model answered ' . $res->code . ': ' . substr($body, 0, 200));
		}
		my $binary = $res->body;
		return (undef, undef, 'the image model returned nothing') unless defined $binary && length $binary;
		# Workers AI answers in two shapes: raw image bytes (Phoenix returns
		# JPEG), or a JSON envelope whose result.image is base64 (the flux
		# models). Decode the envelope, and read the format from the bytes
		# when the provider did not declare an image content type.
		my $ctype = eval { $res->headers->content_type } || '';
		$ctype = '' if ref $ctype;
		if ($ctype !~ m{^image/} && $binary =~ /\A\s*\{/) {
			my $envelope = eval { decode_json($binary) } || {};
			my $b64 = (ref $envelope eq 'HASH' && ref $envelope->{'result'} eq 'HASH')
				? $envelope->{'result'}->{'image'} : undef;
			return (undef, undef, 'the image model returned no image')
				unless defined $b64 && !ref $b64 && length $b64;
			$b64 =~ s{\Adata:[^;,]+;base64,}{}i;
			my $decoded = eval { MIME::Base64::decode_base64($b64) };
			return (undef, undef, 'the image model returned no image')
				unless defined $decoded && length $decoded;
			$binary = $decoded;
			$ctype = '';
		}
		if ($ctype !~ m{^image/}) {
			$ctype = (substr($binary, 0, 3) eq "\xff\xd8\xff") ? 'image/jpeg'
				: (substr($binary, 0, 8) eq "\x89PNG\r\n\x1a\n") ? 'image/png'
				: (length($binary) >= 12 && substr($binary, 0, 4) eq 'RIFF' && substr($binary, 8, 4) eq 'WEBP') ? 'image/webp'
				: 'image/png';
		}
		return ($binary, $ctype, undef);
	}
	# any other model: whatever the chat layer hands back as an image part (a
	# multimodal model that draws, or a URL to fetch). The chat layer has no size
	# field, so a canvas is asked for in the prompt - a model that draws listens to
	# it or ignores it, and a locally hosted one is where this path is headed
	my $ask = $prompt;
	if ($data->{'width'} && $data->{'height'}) {
		$ask .= ' Produce the image at ' . int($data->{'width'}) . ' by ' . int($data->{'height'}) . ' pixels.';
	}
	my ($parts, $err) = &ai_chat_parts($model, [ { role => 'user', content => $ask } ]);
	return (undef, undef, $err || 'the model returned nothing readable') if $err;
	foreach my $part ( @{$parts || []} ) {
		next unless ($part->{'type'} || '') eq 'image';
		if ($part->{'data'}) {
			my $bytes = MIME::Base64::decode_base64($part->{'data'});
			return ($bytes, $part->{'mime'} || 'image/png', undef) if $bytes && length $bytes;
		}
		elsif ($part->{'url'}) {
			next unless $ai_media_url_ok->($part->{'url'});
			my $old_redirects = $ua->max_redirects;
			$ua->max_redirects(0);
			my $fetch = $ua->get($part->{'url'});
			$ua->max_redirects($old_redirects);
			my $bytes = $fetch->res->body;
			return ($bytes, $fetch->res->headers->content_type || 'image/png', undef) if $bytes && length $bytes;
		}
	}
	return (undef, undef, 'the model answered without an image');
}

# Image to image: the chosen editing model is handed a picture and a request and
# answers with the edited picture. OpenAI's gpt-image models take a multipart
# edit at /images/edits, Google's image models take an inline_data turn at
# generateContent, Cloudflare's @cf models run at run/{model}, and every other
# model goes through the chat layer and its image parts. Returns
# ($bytes, $mime, $error), the same shape as ai_text_to_image.
sub ai_image_edit {
	my ($data) = @_;
	$data ||= {};
	my $prompt = $data->{'prompt'} || '';
	return (undef, undef, 'no prompt') unless length $prompt;
	# "How much to change" is only a native field on Cloudflare; the other
	# providers read the request text alone. Compose one instruction here so
	# the slider means the same thing everywhere, and derive the percentage
	# from the same 0.05..0.95 range Cloudflare is sent, so the two cannot
	# disagree.
	my $strength_pct = sub {
		my $v = shift;
		return undef unless defined $v && $v =~ /\A\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)\s*\z/;
		my $pct = int(( $v + 0 ) * 100 + 0.5);
		$pct = 5 if $pct < 5;
		$pct = 95 if $pct > 95;
		return $pct;
	};
	my $change = $strength_pct->($data->{'strength'});
	my $ask = $prompt;
	$ask .= " Change about $change% of the picture." if defined $change;
	$ask .= ' Keep the composition and every part of the picture the request does not mention unchanged.';
	my $image = defined $data->{'image'} ? $data->{'image'} : '';
	my $mime = $data->{'mime'} || 'image/png';
	if ($image =~ /^data:([^;,]+)?;base64,(.*)$/s) {
		my ($dm, $payload) = ($1, $2);
		$mime = $dm if defined $dm && length $dm;
		$image = $payload;
	}
	$image =~ s/\s+//g;
	return (undef, undef, 'no image') unless length $image;
	my $model = $data->{'model'} || &subs::setting_grabber({ app => 'mail', setting => 'image_edit_assistant' });
	return (undef, undef, 'no image editing model is set (Configure, Plat, Image editing)') unless $model;
	my @key_settings = &subs::ai_key_settings();
	my $settings = eval { &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_account', 'cloudflare_token', @key_settings ] }) } || {};
	my $secret = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		my $d = eval { &subs::note_decrypter(&subs::suds_grabber(), $v) };
		return ($d && length $d) ? $d : $v;
	};
	my $ua = Mojo::UserAgent->new(connect_timeout => 10, inactivity_timeout => 300, request_timeout => 600);
	my $provider = &subs::ai_model_provider($model);
	$provider = $ai_model_provider_of->($model) unless defined $provider && length $provider;
	my ($real) = $model =~ /^[a-z][a-z0-9_]*:(.+)$/ ? ($1) : ($model);
	my ($safe_ask, $pf_err) = $ai_privacy_text->($provider, 'image_edit', $ask, {});
	return (undef, undef, $pf_err) if defined $pf_err;
	$ask = $safe_ask;
	# The uploaded picture may carry EXIF/GPS/text metadata; strip it before a
	# remote edit call, the same way the model wire cleans an image part.
	my $pf_policy = eval { ($_subs_provides->('privacy_filter_policy')) ? &subs::privacy_filter_policy($provider, 'image_edit', {}) : undef };
	if (ref $pf_policy eq 'HASH' && $pf_policy->{'enabled'}) {
		eval { require 'JawnOS/Domain/PrivacyFilter.pm' } unless defined &subs::_pf_clean_image_data;
		if (defined &subs::_pf_clean_image_data) {
			my $clean = eval { &subs::_pf_clean_image_data($image) };
			$image = $clean if defined $clean && length $clean;
		}
	}

	# Alibaba's Qwen-Image models edit through the multimodal-generation endpoint:
	# the picture and the instruction ride one content array, and the answer is
	# output.choices[0].message.content[0].image.
	if ($provider eq 'alibaba_subscription' && $real =~ /^qwen-image-/i) {
		my $key = $alibaba_subscription_key->($settings);
		return (undef, undef, 'no Alibaba (subscription) API key is set (Configure, Plat, Provider access)') unless length $key;
		my $data_url = 'data:' . $mime . ';base64,' . $image;
		my $payload = {
			model => $real,
			input => { messages => [ { role => 'user', content => [ { image => $data_url }, { text => $ask } ] } ] },
		};
		my $tx = $ua->post($alibaba_subscription_base . '/api/v1/services/aigc/multimodal-generation/generation' => {
			'Authorization' => 'Bearer ' . $key,
			'Content-Type'  => 'application/json',
		} => json => $payload);
		return (undef, undef, 'could not reach the image model: ' . $tx->error->{'message'}) if $tx->error;
		my $res = $tx->res;
		return (undef, undef, 'the image model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200)) unless $res->is_success;
		my $body = eval { $res->json } || {};
		my ($bytes, $omime, $err) = $alibaba_subscription_media_result->($ua, $body, 'image/png');
		return (undef, undef, $err) if $err;
		return ($bytes, $omime || 'image/png', undef);
	}

	# OpenAI's edit endpoint takes the picture as a multipart file, never base64.
	if ($provider eq 'openai' && $real =~ /gpt-image/i) {
		my $key = $secret->($settings->{'openai_key'});
		return (undef, undef, 'no OpenAI key is set (Configure, Plat, Provider access)') unless length $key;
		my $w = ($data->{'width'} || 0) + 0;
		my $h = ($data->{'height'} || 0) + 0;
		my $aspect = ($w > 0 && $h > 0) ? $w / $h : 1;
		my $size = $aspect > 1.15 ? '1536x1024' : $aspect < 0.87 ? '1024x1536' : '1024x1024';
		my $image_bytes = MIME::Base64::decode_base64($image);
		return (undef, undef, 'no image') unless defined $image_bytes && length $image_bytes;
		my $tx = $ua->post('https://api.openai.com/v1/images/edits' => {
			'Authorization' => 'Bearer ' . $key,
		} => form => {
			model          => $real,
			prompt         => $ask,
			image          => { content => $image_bytes, filename => 'image.png', 'Content-Type' => $mime },
			size           => $size,
			n              => 1,
			input_fidelity => 'high',
		});
		return (undef, undef, 'could not reach OpenAI: ' . $tx->error->{'message'}) if $tx->error;
		my $res = $tx->res;
		return (undef, undef, 'the image model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200))
			unless $res->is_success;
		my $body = eval { $res->json } || {};
		my $item = (ref $body->{'data'} eq 'ARRAY') ? $body->{'data'}->[0] : undef;
		if (ref $item eq 'HASH' && defined $item->{'b64_json'} && length $item->{'b64_json'}) {
			my $out = MIME::Base64::decode_base64($item->{'b64_json'});
			return ($out, 'image/png', undef) if defined $out && length $out;
		}
		if (ref $item eq 'HASH' && $item->{'url'} && $ai_media_url_ok->($item->{'url'})) {
			my $old_redirects = $ua->max_redirects;
			$ua->max_redirects(0);
			my $fetch = $ua->get($item->{'url'});
			$ua->max_redirects($old_redirects);
			my $bytes = $fetch->res ? $fetch->res->body : undef;
			my $type = $fetch->res ? $fetch->res->headers->content_type : undef;
			return ($bytes, $type || 'image/png', undef) if defined $bytes && length $bytes;
		}
		return (undef, undef, 'the model answered without an image');
	}

	# Gemini's image models answer a generateContent turn with inline_data.
	if ($provider eq 'google' && $real =~ /image/i) {
		my $key = $secret->($settings->{'google_key'});
		return (undef, undef, 'no Google key is set (Configure, Plat, Provider access)') unless length $key;
		my $url = 'https://generativelanguage.googleapis.com/v1beta/models/' . $real . ':generateContent?key=' . url_escape($key);
		my $payload = {
			contents => [ { role => 'user', parts => [ { text => $ask }, { inline_data => { mime_type => $mime, data => $image } } ] } ],
			generationConfig => { responseModalities => [ 'TEXT', 'IMAGE' ] },
		};
		my $tx = $ua->post($url => { 'Content-Type' => 'application/json' } => json => $payload);
		return (undef, undef, 'could not reach Google: ' . $tx->error->{'message'}) if $tx->error;
		my $res = $tx->res;
		return (undef, undef, 'the image model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200))
			unless $res->is_success;
		my $body = eval { $res->json } || {};
		my $parts = $body->{'candidates'}->[0]->{'content'}->{'parts'};
		foreach my $part ( @{ ref $parts eq 'ARRAY' ? $parts : [] } ) {
			my $inline = $part->{'inline_data'} || $part->{'inlineData'};
			next unless ref $inline eq 'HASH' && defined $inline->{'data'};
			my $out = MIME::Base64::decode_base64($inline->{'data'});
			return ($out, $inline->{'mime_type'} || $inline->{'mimeType'} || 'image/png', undef)
				if defined $out && length $out;
		}
		return (undef, undef, 'the model answered without an image');
	}

	# Cloudflare's run/{model} takes prompt, image and strength. Its img2img input
	# shape is model-specific (the image is base64 for some, an array for others),
	# so it is passed in the common shape and a provider's refusal is reported
	# rather than guessed at.
	if ($provider eq 'cloudflare') {
		my $account = $settings->{'cloudflare_account'};
		my $token = $secret->($settings->{'cloudflare_token'});
		return (undef, undef, 'no Cloudflare account is set (Configure, Plat, Provider access)') unless $account;
		return (undef, undef, 'no Cloudflare token is set (Configure, Plat, Provider access)') unless length $token;
		my $strength = defined $data->{'strength'} ? $data->{'strength'} : 0.5;
		$strength = 0.05 if $strength < 0.05;
		$strength = 0.95 if $strength > 0.95;
		my $url = 'https://api.cloudflare.com/client/v4/accounts/' . $account . '/ai/run/' . $model;
		my $tx = $ua->post($url => {
			'Authorization' => 'Bearer ' . $token,
			'Content-Type'  => 'application/json',
		} => json => { prompt => $ask, image => $image, strength => $strength });
		return (undef, undef, 'could not reach Cloudflare: ' . $tx->error->{'message'}) if $tx->error;
		my $res = $tx->res;
		return (undef, undef, 'the image model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200))
			unless $res->is_success;
		my $binary = $res->body;
		return (undef, undef, 'the image model returned nothing') unless defined $binary && length $binary;
		return ($binary, 'image/png', undef);
	}

	# Any other model: whatever the chat layer hands back as an image part.
	my ($parts, $err) = &subs::ai_chat_parts(
		$model,
		[ { role => 'user', content => $ask, images => [ { data => $image, mime => $mime } ] } ],
		undef,
		'image_edit_assistant',
	);
	return (undef, undef, $err || 'the model returned nothing readable') if $err;
	foreach my $part ( @{$parts || []} ) {
		next unless ($part->{'type'} || '') eq 'image';
		if ($part->{'data'}) {
			my $out = MIME::Base64::decode_base64($part->{'data'});
			return ($out, $part->{'mime'} || 'image/png', undef) if $out && length $out;
		}
		elsif ($part->{'url'}) {
			next unless $ai_media_url_ok->($part->{'url'});
			my $old_redirects = $ua->max_redirects;
			$ua->max_redirects(0);
			my $fetch = $ua->get($part->{'url'});
			$ua->max_redirects($old_redirects);
			my $bytes = $fetch->res ? $fetch->res->body : undef;
			my $type = $fetch->res ? $fetch->res->headers->content_type : undef;
			return ($bytes, $type || 'image/png', undef) if $bytes && length $bytes;
		}
	}
	return (undef, undef, 'the model answered without an image');
}

# The audio/video twin of ai_text_to_image's generic path: the chosen generation
# model is asked for the media and the first part of the right kind it returns is
# the answer. Pen uses this so a described audio/video prompt is filed by the
# agent that takes care of that kind.
sub ai_text_to_media {
	my ($kind, $data) = @_;
	my $prompt = $data->{'prompt'} || '';
	return (undef, undef, 'no prompt') unless length $prompt;
	my $setting = ($kind eq 'audio' ? 'text_to_audio_assistant' : 'text_to_video_assistant');
	my $label = ($kind eq 'audio' ? 'Audio' : 'Video');
	my $model = $data->{'model'} || &subs::setting_grabber({ app => 'mail', setting => $setting });
	return (undef, undef, "no $kind model is set (Configure, Plat, $label generation)") unless $model;
	my $provider = $ai_model_provider_of->($model);
	my ($safe_prompt, $pf_err) = $ai_privacy_text->($provider, 'media_generator', $prompt, {});
	return (undef, undef, $pf_err) if defined $pf_err;
	$prompt = $safe_prompt;
	# a dedicated video provider (Google Veo) runs a job on its side and is polled,
	# not asked as a chat turn; the chat layer is the fallback for everything else
	return &ai_text_to_video_veo($model, $prompt, $data) if $kind eq 'video' && $model =~ /^(?:google:)?veo/i;
	my $ua = Mojo::UserAgent->new(connect_timeout => 10, inactivity_timeout => 300, request_timeout => 600);
	if ($provider eq 'alibaba_subscription') {
		my $real = $model; $real =~ s/^alibaba_subscription://;
		if ($kind eq 'audio' && $real =~ /(?:tts|cosyvoice|speech)/i) {
			my @key_settings = &subs::ai_key_settings();
			my $settings = &subs::settings_grabber({ app => 'mail', settings => [ @key_settings ] });
			my $key = $alibaba_subscription_key->($settings);
			return (undef, undef, 'no Alibaba (subscription) API key is set (Configure, Plat, Provider access)') unless length $key;
			my $payload = {
				model => $real,
				input => {
					text => $prompt,
					voice => ($data->{'voice'} || 'longanhuan_v3.6'),
					format => ($data->{'format'} || 'mp3'),
					sample_rate => int($data->{'sample_rate'} || 24000),
				},
			};
			my $tx = $ua->post($alibaba_subscription_base . '/api/v1/services/audio/tts/SpeechSynthesizer' => {
				'Authorization' => 'Bearer ' . $key,
				'Content-Type'  => 'application/json',
			} => json => $payload);
			return (undef, undef, 'could not reach the audio model: ' . $tx->error->{'message'}) if $tx->error;
			my $res = $tx->res;
			return (undef, undef, 'the audio model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200)) unless $res->is_success;
			my $body = eval { $res->json } || {};
			my ($bytes, $omime, $err) = $alibaba_subscription_media_result->($ua, $body, 'audio/mpeg');
			return (undef, undef, $err) if $err;
			return ($bytes, $omime || 'audio/mpeg', undef);
		}
		if ($kind eq 'video' && $real =~ /(?:video|happy|wan)/i) {
			my @key_settings = &subs::ai_key_settings();
			my $settings = &subs::settings_grabber({ app => 'mail', settings => [ @key_settings ] });
			my $key = $alibaba_subscription_key->($settings);
			return (undef, undef, 'no Alibaba (subscription) API key is set (Configure, Plat, Provider access)') unless length $key;
			my $params = {
				resolution => ($data->{'resolution'} || '720P'),
				ratio => ($data->{'ratio'} || ($real eq 'happywan' ? 'adaptive' : '16:9')),
				duration => int($data->{'duration'} || 5),
			};
			my $payload = { model => $real, input => { prompt => $prompt }, parameters => $params };
			$payload->{'input'}->{'media'} = $data->{'media'} if ref $data->{'media'} eq 'ARRAY' && @{ $data->{'media'} };
			my $submit = $ua->post($alibaba_subscription_base . '/api/v1/services/aigc/video-generation/video-synthesis' => {
				'Authorization' => 'Bearer ' . $key,
				'Content-Type'  => 'application/json',
				'X-DashScope-Async' => 'enable',
			} => json => $payload);
			return (undef, undef, 'could not reach the video model: ' . $submit->error->{'message'}) if $submit->error;
			my $sres = $submit->res;
			return (undef, undef, 'the video model answered ' . $sres->code . ': ' . substr(($sres->body || ''), 0, 200)) unless $sres->is_success;
			my $sbody = eval { $sres->json } || {};
			my $task_id = $sbody->{'output'}->{'task_id'};
			return (undef, undef, 'the video model did not start a job: ' . substr(($sres->body || ''), 0, 200)) unless defined $task_id && length $task_id;
			my ($video_url, $last_status);
			for (my $i = 0; $i < 90; $i++) {
				sleep 5 if $i;
				my $poll = $ua->get($alibaba_subscription_base . '/api/v1/tasks/' . url_escape($task_id) => { 'Authorization' => 'Bearer ' . $key });
				next if $poll->error;
				my $pb = eval { $poll->res->json } || {};
				my $status = $pb->{'output'}->{'task_status'} || '';
				$last_status = $status if length $status;
				if ($status eq 'SUCCEEDED') { $video_url = $pb->{'output'}->{'video_url'}; last; }
				if ($status eq 'FAILED' || $status eq 'CANCELED' || $status eq 'UNKNOWN') {
					return (undef, undef, 'the video model ' . lc($status) . ': ' . ($pb->{'output'}->{'message'} || $pb->{'message'} || 'no detail'));
				}
			}
			return (undef, undef, 'the video model did not finish in time' . (length($last_status // '') ? ' (last status ' . $last_status . ')' : '')) unless defined $video_url && length $video_url;
			my ($bytes, $omime, $err) = $alibaba_subscription_download->($ua, $video_url);
			return (undef, undef, $err) if $err;
			return ($bytes, $omime || 'video/mp4', undef);
		}
	}
	my $ask = $prompt;
	if ($kind eq 'video' && $data->{'width'} && $data->{'height'}) {
		$ask .= ' Produce the video at ' . int($data->{'width'}) . ' by ' . int($data->{'height'}) . ' pixels.';
	}
	my ($parts, $err) = &ai_chat_parts($model, [ { role => 'user', content => $ask } ]);
	return (undef, undef, $err || 'the model returned nothing readable') if $err;
	foreach my $part ( @{$parts || []} ) {
		next unless ($part->{'type'} || '') eq $kind;
		if ($part->{'data'}) {
			my $bytes = MIME::Base64::decode_base64($part->{'data'});
			return ($bytes, $part->{'mime'}, undef) if $bytes && length $bytes;
		}
		elsif ($part->{'url'}) {
			next unless $ai_media_url_ok->($part->{'url'});
			my $old_redirects = $ua->max_redirects;
			$ua->max_redirects(0);
			my $fetch = $ua->get($part->{'url'});
			$ua->max_redirects($old_redirects);
			my $bytes = $fetch->res->body;
			return ($bytes, $fetch->res->headers->content_type || '', undef) if $bytes && length $bytes;
		}
	}
	return (undef, undef, "the model answered without $kind");
}

# The text-to-speech models the house knows, by provider. A pure map so the Plat
# role, the options list and the request builder agree on one shelf; a provider
# only offers these when its key is set.
our %ai_tts_models = (
	openai => [
		{ model => 'tts-1',           label => 'TTS 1' },
		{ model => 'tts-1-hd',        label => 'TTS 1 HD' },
		{ model => 'gpt-4o-mini-tts', label => 'GPT-4o mini TTS' },
	],
	groq => [
		{ model => 'canopylabs/orpheus-v1-english', label => 'Orpheus v1 English' },
	],
	cloudflare => [
		{ model => '@cf/myshell-ai/melotts', label => 'MyShell MeloTTS' },
		{ model => '@cf/deepgram/aura-1',    label => 'Deepgram Aura 1' },
		{ model => '@cf/deepgram/aura-2-en', label => 'Deepgram Aura 2 English' },
		{ model => '@cf/deepgram/aura-2-es', label => 'Deepgram Aura 2 Spanish' },
	],
);

# Which provider a speech model id names. A bare name is OpenAI, @cf/... is
# Cloudflare, and a "provider:model" prefix wins over both. Groq's retired
# PlayAI name is mapped to the model that replaced it, as the spec always did.
sub ai_tts_provider {
	my ($model) = @_;
	return () unless defined $model && length $model;
	return ('cloudflare', $model) if $model =~ /^\@cf/;
	my ($provider, $real) = ('openai', $model);
	if ($model =~ /^([a-z][a-z0-9_]*):(.+)$/) { ($provider, $real) = ($1, $2); }
	return () unless $provider eq 'openai' || $provider eq 'groq' || $provider eq 'cloudflare' || &subs::ai_provider_is_custom($provider);
	# Groq retired the PlayAI speech model in favour of Orpheus. A house that
	# still carries text_to_audio_assistant = groq:playai-tts (the value the Plat
	# page wrote) keeps its spoken replies by asking for the current model; the
	# log names the model that actually spoke.
	$real = 'canopylabs/orpheus-v1-english'
		if $provider eq 'groq' && $real eq 'playai-tts';
	return ($provider, $real);
}

# The OpenAI-compatible /audio/speech payload: the model, the words, a voice the
# provider names, and the format the caller asked for. OpenAI also accepts a
# speed factor and, on gpt-4o-mini-tts, free-form delivery instructions; those
# are honoured only for OpenAI, never for Groq, which shares the shape but not
# the fields.
sub ai_tts_openai_payload {
	my ($provider, $real, $text, $opts) = @_;
	$opts ||= {};
	my $voice = $opts->{'voice'} || (($provider eq 'groq') ? 'hannah' : 'alloy');
	my $payload = {
		model           => $real,
		input           => $text,
		voice           => $voice,
		response_format => ($opts->{'format'} || 'wav'),
	};
	if ($provider eq 'openai') {
		if (defined $opts->{'speed'} && !ref $opts->{'speed'}
			&& "$opts->{'speed'}" =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/) {
			my $speed = $opts->{'speed'} + 0;
			$speed = 0.25 if $speed < 0.25;
			$speed = 4 if $speed > 4;
			$payload->{'speed'} = $speed;
		}
		if (defined $real && $real =~ /gpt-4o-mini-tts/
			&& defined $opts->{'instructions'} && !ref $opts->{'instructions'}
			&& length $opts->{'instructions'}) {
			$payload->{'instructions'} = "$opts->{'instructions'}";
		}
	}
	return $payload;
}

# The Cloudflare Workers AI speech payload. MeloTTS takes prompt + lang; the
# Deepgram Aura models take text; anything else gets the common prompt field.
# Aura-2 exposes speaker/text/encoding/container/sample-rate/bit-rate only: it
# has no speed or style field, and its pacing comes from the text itself. Do not
# invent a speaker-per-mood here.
sub ai_tts_cloudflare_payload {
	my ($model, $text) = @_;
	my $m = lc($model || '');
	return { prompt => $text, lang => 'en' } if $m =~ /melotts/;
	return { text => $text } if $m =~ /(?:deepgram|aura)/;
	return { prompt => $text };
}

# The providers that currently have a key, and the settings read once. Shared by
# the options list and the daily refresh so the two agree on who is offered.
sub ai_tts_configured {
	my @keys = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_account', 'cloudflare_token', @keys ] }) || {};
	my %has = (
		openai     => (defined $settings->{'openai_key'} && length $settings->{'openai_key'}) ? 1 : 0,
		groq       => (defined $settings->{'groq_key'} && length $settings->{'groq_key'}) ? 1 : 0,
		cloudflare => ($settings->{'cloudflare_account'} && $settings->{'cloudflare_token'}) ? 1 : 0,
	);
	return (\%has, $settings);
}

# What the last provider probe found. The daily job writes this; the picker only
# reads it. A provider absent from checked has not been proved either way, so
# the static shelf stays as the fallback until the first probe.
sub ai_tts_available {
	my $cached = eval { &subs::cache_get({ app => 'mail', context => 'ai_tts_available' }) };
	return ref $cached eq 'HASH' ? $cached : undef;
}

sub ai_tts_model_live {
	my ($available, $provider, $model) = @_;
	return 1 unless ref $available eq 'HASH' && ref $available->{'checked'} eq 'HASH'
		&& $available->{'checked'}->{$provider};
	my $models = $available->{'models'}->{$provider};
	return 1 unless ref $models eq 'HASH';
	return $models->{$model} ? 1 : 0;
}

# The speech models a house can pick right now: "provider:model" values for
# every provider whose key is populated. Cheap and offline - the Plat page calls
# it while painting. A provider the daily probe has checked shows only the models
# its live list still carries; one not yet checked falls back to the static shelf.
sub ai_tts_options {
	my $options = eval {
		my ($has) = &ai_tts_configured();
		my $available = &ai_tts_available();
		my %label = ( openai => 'OpenAI', groq => 'Groq', cloudflare => 'Cloudflare' );
		my @out;
		foreach my $provider (qw(openai groq cloudflare)) {
			next unless $has->{$provider};
			foreach my $m ( @{ $ai_tts_models{$provider} || [] } ) {
				next unless &ai_tts_model_live($available, $provider, $m->{'model'});
				push @out, {
					value => $provider . ':' . $m->{'model'},
					label => $label{$provider} . ' · ' . $m->{'label'},
				};
			}
		}
		foreach my $p ( @{ &subs::ai_providers() } ) {
			my $pid = $p->{'id'} || '';
			next unless &subs::ai_provider_is_custom($pid);
			next unless eval { &subs::ai_provider_ready($pid) };
			my $specs = ref $p->{'model_specs'} eq 'HASH' ? $p->{'model_specs'} : {};
			foreach my $name ( @{ $p->{'models'} || [] } ) {
				my $spec = $specs->{$name};
				my @caps = &subs::ai_model_caps($pid, $name, $spec);
				next unless grep { $_ eq 'audio-gen' } @caps;
				push @out, {
					value => $pid . ':' . $name,
					label => ($p->{'label'} || $pid) . ' · ' . (($spec && $spec->{'display_name'}) ? $spec->{'display_name'} : $name),
				};
			}
		}
		\@out;
	};
	return ref $options eq 'ARRAY' ? $options : [];
}

# Refresh every configured provider's model list and cache the TTS-bearing names.
# The utility job ai_models_refresh runs this once a day. A provider whose probe
# fails keeps the last good list, so one outage never empties the picker; a
# provider never yet checked leaves its static shelf in place.
sub ai_tts_models_refresh {
	my $now = &subs::rightNow();
	my $old = &ai_tts_available() || {};
	my $out = {
		at      => $now,
		models  => ref $old->{'models'} eq 'HASH'  ? { %{ $old->{'models'} } }  : {},
		checked => ref $old->{'checked'} eq 'HASH' ? { %{ $old->{'checked'} } } : {},
		failed  => {},
	};
	my ($has, $cfg) = &ai_tts_configured();
	if ($has->{'cloudflare'}) {
		my $list = eval { &subs::cloudflare_model_list() };
		if (ref $list eq 'ARRAY') {
			my %names;
			foreach my $mi (@{$list}) {
				my $n = $mi->{'model'} || $mi->{'name'};
				$names{$n} = 1 if defined $n && length $n;
			}
			$out->{'models'}->{'cloudflare'} = \%names;
			$out->{'checked'}->{'cloudflare'} = 1;
		}
		else { $out->{'failed'}->{'cloudflare'} = 1; }
	}
	my %key = ( openai => 'openai_key', groq => 'groq_key' );
	my %url = (
		openai => 'https://api.openai.com/v1/models',
		groq   => 'https://api.groq.com/openai/v1/models',
	);
	foreach my $provider (qw(openai groq)) {
		next unless $has->{$provider};
		my $raw = $cfg->{ $key{$provider} } // '';
		my $token = eval { &subs::note_decrypter(&subs::suds_grabber(), $raw) };
		$token = $raw unless defined $token && length $token;
		unless (defined $token && length $token) { $out->{'failed'}->{$provider} = 1; next; }
		my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 8, request_timeout => 12);
		my $tx = eval { $ua->get($url{$provider} => { 'Authorization' => 'Bearer ' . $token }) };
		my $data = ($tx && !$tx->error && $tx->res->is_success) ? eval { decode_json($tx->res->body) } : undef;
		if (ref $data eq 'HASH' && ref $data->{'data'} eq 'ARRAY') {
			my %names;
			foreach my $row ( @{ $data->{'data'} } ) {
				my $id = ref $row eq 'HASH' ? $row->{'id'} : undef;
				$names{$id} = 1 if defined $id && length $id;
			}
			$out->{'models'}->{$provider} = \%names;
			$out->{'checked'}->{$provider} = 1;
		}
		else { $out->{'failed'}->{$provider} = 1; }
	}
	&subs::cache_set({ app => 'mail', context => 'ai_tts_available', warranty => '-36h' }, $out);
	return $out;
}

# The human label for a saved speech model, from the same options list the
# pickers use. A retired Groq PlayAI setting maps to its current Orpheus model,
# so the label names what will actually answer; an option the house does not
# currently offer (no key) still gets the provider's own model name.
sub ai_tts_label {
	my ($model) = @_;
	return '' unless defined $model && length $model;
	my ($provider, $real) = &ai_tts_provider($model);
	return $model unless $provider && defined $real && length $real;
	foreach my $opt ( @{ &ai_tts_options() } ) {
		my ($p, $m) = split /:/, $opt->{'value'}, 2;
		return $opt->{'label'} if defined $p && defined $m && $p eq $provider && $m eq $real;
	}
	return $real;
}

# The request an OpenAI-compatible /audio/speech endpoint expects. Kept apart
# from the call so the shape can be tested without a provider or a key: the
# voice reply asks for a WAV, but the transcode accepts whatever it sends.
# Returns (provider, real model, url, key setting, payload) or ().
sub ai_text_to_speech_spec {
	my ($model, $text, $opts) = @_;
	$opts ||= {};
	return () unless defined $model && length $model;
	return () unless defined $text && length $text;
	my ($provider, $real) = &ai_tts_provider($model);
	# The spec stays the OpenAI-compatible shape; Cloudflare builds its own
	# request in ai_text_to_speech_request below.
	return () unless $provider && ($provider eq 'openai' || $provider eq 'groq' || &subs::ai_provider_is_custom($provider));
	my ($safe_text, $pf_err) = $ai_privacy_text->($provider, 'speech', $text, $opts);
	return () if defined $pf_err;
	$text = $safe_text;
	my ($url, $key_setting);
	if (&subs::ai_provider_is_custom($provider)) {
		my $spec = &subs::ai_custom_model_spec($model);
		return () unless ref $spec eq 'HASH';
		my $endpoint = $spec->{'endpoint'} || {};
		$url = &subs::ai_custom_endpoint_url($endpoint->{'base_url'}, 'audio/speech');
		$key_setting = $endpoint->{'key_setting'};
	}
	else {
		my %endpoint = (
			openai => 'https://api.openai.com/v1/audio/speech',
			groq   => 'https://api.groq.com/openai/v1/audio/speech',
		);
		my %key = ( openai => 'openai_key', groq => 'groq_key' );
		$url = $endpoint{$provider};
		$key_setting = $key{$provider};
	}
	return ($provider, $real, $url, $key_setting, &ai_tts_openai_payload($provider, $real, $text, $opts));
}

# One speech request as data: where to POST, the headers, the payload and how
# the body must be read. Covers the OpenAI-compatible providers and Cloudflare
# Workers AI. Returns () when the model is unknown or its key is missing.
sub ai_text_to_speech_request {
	my ($model, $text, $opts) = @_;
	$opts ||= {};
	return () unless defined $model && length $model;
	return () unless defined $text && length $text;
	my ($provider, $real) = &ai_tts_provider($model);
	return () unless $provider;
	my ($safe_text, $pf_err) = $ai_privacy_text->($provider, 'speech', $text, $opts);
	return () if defined $pf_err;
	$text = $safe_text;
	my $suds = eval { &subs::suds_grabber() };
	my $secret = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		my $d = eval { &subs::note_decrypter($suds, $v) };
		return (defined $d && length $d) ? $d : $v;
	};
	if ($provider eq 'cloudflare') {
		my $settings = eval { &subs::settings_grabber({ app => 'mail', settings => [ 'cloudflare_account', 'cloudflare_token' ] }) } || {};
		my $account = $settings->{'cloudflare_account'};
		my $token = $secret->($settings->{'cloudflare_token'});
		return () unless defined $account && length $account && defined $token && length $token;
		return {
			provider => 'cloudflare',
			model    => $real,
			url      => 'https://api.cloudflare.com/client/v4/accounts/' . $account . '/ai/run/' . $real,
			headers  => { 'Authorization' => 'Bearer ' . $token, 'Content-Type' => 'application/json' },
			payload  => &ai_tts_cloudflare_payload($real, $text),
			decode   => 'json_audio',
		};
	}
	my (%endpoint, %key);
	if (&subs::ai_provider_is_custom($provider)) {
		my $spec = &subs::ai_custom_model_spec($model);
		return () unless ref $spec eq 'HASH';
		my $ep = $spec->{'endpoint'} || {};
		$endpoint{$provider} = &subs::ai_custom_endpoint_url($ep->{'base_url'}, 'audio/speech');
		$key{$provider} = $ep->{'key_setting'};
	}
	else {
		%endpoint = (
			openai => 'https://api.openai.com/v1/audio/speech',
			groq   => 'https://api.groq.com/openai/v1/audio/speech',
		);
		return () unless $endpoint{$provider};
		%key = ( openai => 'openai_key', groq => 'groq_key' );
	}
	my $settings = eval { &subs::settings_grabber({ app => 'mail', settings => [ $key{$provider} ] }) } || {};
	my $token = $secret->($settings->{ $key{$provider} });
	return () unless defined $token && length $token;
	return {
		provider => $provider,
		model    => $real,
		url      => $endpoint{$provider},
		headers  => { 'Authorization' => 'Bearer ' . $token },
		payload  => &ai_tts_openai_payload($provider, $real, $text, $opts),
		decode   => 'raw',
	};
}

# Read a speech response into bytes. A body the provider labels audio, or one
# that is not JSON at all, is already the audio. A JSON answer carries base64 in
# result.audio (or result itself, or a top-level audio), which is decoded here.
# Returns (bytes, mime, error) and never dies.
sub ai_tts_decode_body {
	my ($content_type, $body) = @_;
	$content_type = '' unless defined $content_type;
	return (undef, undef, 'the speech model returned nothing') unless defined $body && length $body;
	return ($body, $content_type, undef) if $content_type =~ m{^audio/}i;
	my $data = eval { decode_json($body) };
	return ($body, 'audio/wav', undef) unless ref $data;
	my $b64;
	if (ref $data eq 'HASH') {
		my $r = $data->{'result'};
		if (ref $r eq 'HASH') {
			$b64 = $r->{'audio'};
			$b64 = $r->{'audio_base64'} unless defined $b64 && length $b64;
		}
		elsif (defined $r && !ref $r && length $r) {
			# Cloudflare sometimes hands back the base64 string as result itself.
			$b64 = $r;
		}
		unless (defined $b64 && length $b64) {
			my $a = $data->{'audio'};
			$b64 = $a if defined $a && !ref $a && length $a;
		}
	}
	return (undef, undef, 'the speech model returned no audio') unless defined $b64 && length $b64;
	my $bytes = eval { decode_base64($b64) };
	return (undef, undef, 'the speech model returned unreadable audio') unless defined $bytes && length $bytes;
	return ($bytes, 'audio/wav', undef);
}

# Text -> spoken audio through that endpoint. Returns (bytes, mime, error) so a
# caller can fall back (no key, no credit, provider down) without guessing.
# Used where the machine has no local piper: the Android app runtime, by
# design, runs no glibc binary and ships no python, so a reply there would
# otherwise be text only.
sub ai_text_to_speech_result {
	my ($text, $model, $opts) = @_;
	$opts ||= {};
	my ($provider) = &ai_tts_provider($model);
	return (undef, undef, 'no speech model is set (Configure, Plat, Audio)') unless $provider && defined $text && length $text;
	my $req = eval { &ai_text_to_speech_request($model, $text, $opts) };
	return (undef, undef, "no $provider key is set (Configure, Plat, Provider access)") unless ref $req eq 'HASH';
	my $ua = Mojo::UserAgent->new(connect_timeout => 6, inactivity_timeout => 20, request_timeout => 25);
	my $tx = $ua->post($req->{'url'} => $req->{'headers'} => json => $req->{'payload'});
	if ($tx->error) {
		# A provider error (429, 400, 410) arrives through $tx->error too. Keep
		# the response body: it names the reason (rate limit, a retired model,
		# a rejected voice) and the fallback log can say why it fell back.
		my $detail = '';
		my $res = $tx->res;
		if ($res && !$res->is_success && length($res->body || '')) {
			my $body = $res->body;
			$body =~ s/\s+/ /g;
			$detail = ': ' . substr($body, 0, 300);
		}
		return (undef, undef, 'could not reach ' . $req->{'provider'} . ': '
			. $tx->error->{'message'} . $detail);
	}
	my $res = $tx->res;
	return (undef, undef, 'the speech model answered ' . $res->code . ': ' . substr(($res->body || ''), 0, 200))
		unless $res->is_success;
	my ($bytes, $mime, $err) = &ai_tts_decode_body($res->headers->content_type, $res->body);
	return (undef, undef, $err || 'the speech model returned nothing') unless defined $bytes && length $bytes;
	return ($bytes, $mime || 'audio/wav', undef);
}

# The same speech request, read as a stream: audio bytes are handed to $write as
# they arrive, so a player or a watch can start before the provider finishes.
# Returns (1, undef) when audio was written, (undef, $error) when nothing usable
# arrived. Cloudflare's MeloTTS/Aura answer is JSON with base64, not an audio
# stream, so it is decoded whole and written once - the caller's full-file
# fallback, kept here so every provider takes one path.
sub ai_text_to_speech_stream {
	my ($text, $model, $opts, $write) = @_;
	$opts ||= {};
	return (undef, 'no audio writer') unless ref $write eq 'CODE';
	my ($provider) = &ai_tts_provider($model);
	return (undef, 'no speech model is set (Configure, Plat, Audio)')
		unless $provider && defined $text && length $text;
	my $req = eval { &ai_text_to_speech_request($model, $text, $opts) };
	return (undef, "no $provider key is set (Configure, Plat, Provider access)")
		unless ref $req eq 'HASH';
	# Workers AI answers JSON (base64 audio), so it cannot stream: decode it and
	# write the one blob. This is the full-file fallback inside the stream API.
	if (($req->{'decode'} || '') eq 'json_audio') {
		my ($bytes, undef, $err) = &ai_text_to_speech_result($text, $model, $opts);
		return (undef, $err || 'the speech model returned nothing')
			unless defined $bytes && length $bytes;
		$write->($bytes);
		return (1, undef);
	}
	my $ua = Mojo::UserAgent->new(connect_timeout => 6, inactivity_timeout => 20, request_timeout => 60);
	my $tx = $ua->build_tx(POST => $req->{'url'} => $req->{'headers'} => json => $req->{'payload'});
	my $wrote = 0;
	# Chunks are only the audio: a provider that answered with an error (or a
	# JSON body) leaves $wrote at zero and is handled after the response ends.
	$tx->res->content->on(read => sub {
		my (undef, $chunk) = @_;
		return unless defined $chunk && length $chunk;
		return unless $tx->res->is_success;
		my $type = $tx->res->headers->content_type || '';
		return unless $type =~ m{^audio/}i || $type =~ m{octet-stream}i;
		$wrote += length $chunk;
		$write->($chunk);
	});
	$ua->start($tx);
	if ($tx->error) {
		my $detail = '';
		my $res = $tx->res;
		if ($res && !$res->is_success && length($res->body || '')) {
			my $body = $res->body;
			$body =~ s/\s+/ /g;
			$detail = ': ' . substr($body, 0, 300);
		}
		return (undef, 'could not reach ' . $req->{'provider'} . ': '
			. $tx->error->{'message'} . $detail);
	}
	my $res = $tx->res;
	unless ($res->is_success) {
		return (undef, 'the speech model answered ' . $res->code . ': '
			. substr(($res->body || ''), 0, 200));
	}
	return (1, undef) if $wrote;
	# No audio content-type (or no body chunks): a JSON wrapper or an empty
	# answer. Decode it whole, the same shape the full-file call uses.
	my ($bytes, undef, $err) = &ai_tts_decode_body($res->headers->content_type, $res->body);
	return (undef, $err || 'the speech model returned nothing') unless defined $bytes && length $bytes;
	$write->($bytes);
	return (1, undef);
}

# Google Veo, the video-generation job: submit a prompt, poll the long-running
# operation until it is done, then fetch the file it names. Returns
# ($bytes, $mime, $error), the same shape as the other generators.
sub ai_text_to_video_veo {
	my ($model, $prompt, $data) = @_;
	my ($safe_prompt, $pf_err) = $ai_privacy_text->('google', 'video_generator', $prompt, {});
	return (undef, undef, $pf_err) if defined $pf_err;
	$prompt = $safe_prompt;
	my @key_settings = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ @key_settings ] });
	my $key = eval { &subs::note_decrypter(&subs::suds_grabber(), $settings->{'google_key'}) } || $settings->{'google_key'};
	return (undef, undef, 'no Google key is set (Configure, Plat, Provider access)') unless $key;
	my $name = $model; $name =~ s/^google://;
	my $ua = Mojo::UserAgent->new(connect_timeout => 10, inactivity_timeout => 120, request_timeout => 600);
	my $base = 'https://generativelanguage.googleapis.com/v1beta';
	my $payload = { instances => [ { prompt => $prompt } ] };
	$payload->{'parameters'}->{'aspectRatio'} = $data->{'aspect_ratio'} if $data->{'aspect_ratio'};
	my $submit = $ua->post($base . '/models/' . $name . ':predictLongRunning?key=' . url_escape($key) => json => $payload);
	return (undef, undef, 'could not reach the video model: ' . $submit->error->{'message'}) if $submit->error;
	my $body = eval { return $submit->res->json } || {};
	my $op = $body->{'name'};
	return (undef, undef, 'the video model did not start a job: ' . substr($submit->res->body || '', 0, 200)) unless $op;
	# poll the operation; a Veo render is minutes, so give it a long leash
	my $video_uri;
	for (my $i = 0; $i < 90; $i++) {
		sleep 5 if $i;
		my $poll = $ua->get($base . '/' . $op . '?key=' . url_escape($key));
		next if $poll->error;
		my $pb = eval { return $poll->res->json } || {};
		next unless $pb->{'done'};
		if ($pb->{'error'}) { return (undef, undef, 'the video model failed: ' . ($pb->{'error'}->{'message'} || 'unknown')); }
		$video_uri = $pb->{'response'}->{'generateVideoResponse'}->{'generatedSamples'}->[0]->{'video'}->{'uri'}
			|| $pb->{'response'}->{'generatedVideos'}->[0]->{'video'}->{'uri'};
		last;
	}
	return (undef, undef, 'the video model did not finish in time') unless $video_uri;
	my $sep = (index($video_uri, '?') >= 0) ? '&' : '?';
	# The video URL comes back from the model. It is fetched with the key on it,
	# so it must be a public HTTPS host - the same rule as an image URL.
	return (undef, undef, 'the video URL is not a public host') unless $ai_media_url_ok->($video_uri);
	my $fetch = $ua->get($video_uri . $sep . 'key=' . url_escape($key));
	return (undef, undef, 'could not download the video: ' . $fetch->error->{'message'}) if $fetch->error;
	my $bytes = $fetch->res->body;
	return (undef, undef, 'the video model returned nothing') unless defined $bytes && length $bytes;
	return ($bytes, $fetch->res->headers->content_type || 'video/mp4', undef);
}

# ---- Marker's drawing toolkit (the text-model drawing path) ---------------
# A chat model cannot return pixels, but it can return a plan: a JSON list of
# Marker toolkit operations the page plays back with its own brushes
# (public/js/manager/marker/06_ai_draw.js). The catalogue below is the single
# source of truth for what a plan may hold - the prompt shows it to the model,
# marker_ai_plan_validate() clamps a plan to it, and GET /manager/marker/ai/toolkit
# serves it so the Guide and tests see the same API. Adding a verb here means
# adding its handler in 06_ai_draw.js.
sub marker_ai_toolkit {
	return {
		version => 1,
		ops => [
			{
				op   => 'stroke',
				desc => 'A freehand stroke through the points in order, drawn with one of Marker\'s brushes (pencil, brush, spray or blur; erase:true rubs pixels out).',
				params => [
					{ name => 'points', type => 'points', required => 1, max_points => 400, desc => 'At least one [x,y] point; up to 400.' },
					{ name => 'tool', type => 'enum', values => [qw(pencil brush spray blur)], default => 'pencil' },
					{ name => 'colour', type => 'colour', default => '#000000', desc => 'Hex colour (#rrggbb) or a named colour: black, white, red, orange, yellow, green, blue, purple, pink, brown, grey.' },
					{ name => 'size', type => 'number', min => 1, max => 40, default => 8, desc => 'The Marker brush size (1-40); the drawn stroke is about twice as wide.' },
					{ name => 'opacity', type => 'number', min => 0, max => 1, default => 1 },
					{ name => 'erase', type => 'boolean', default => 0, desc => 'true erases instead of painting.' },
				],
			},
			{
				op   => 'path',
				desc => 'One SVG path - lines, rectangles, circles, ellipses, polygons and curves. fill paints the shape first, then stroke outlines it.',
				params => [
					{ name => 'd', type => 'path', required => 1, max_len => 4000, desc => 'SVG path data, e.g. "M 100 100 L 200 200" or "M 408 300 a 62 52 0 1 0 124 0 a 62 52 0 1 0 -124 0".' },
					{ name => 'stroke', type => 'colour', default => '#000000', desc => 'The outline colour; null or "" for no outline.' },
					{ name => 'width', type => 'number', min => 1, max => 100, default => 4, desc => 'The outline width in pixels.' },
					{ name => 'fill', type => 'colour', desc => 'The shape fill colour; omit for no fill.' },
					{ name => 'opacity', type => 'number', min => 0, max => 1, default => 1 },
				],
			},
			{
				op   => 'fill',
				desc => 'Flood-fill the area at the point, like the paint bucket.',
				params => [
					{ name => 'x', type => 'number', required => 1 },
					{ name => 'y', type => 'number', required => 1 },
					{ name => 'colour', type => 'colour', default => '#000000' },
					{ name => 'tolerance', type => 'number', min => 0, max => 255, default => 32 },
				],
			},
			{
				op   => 'text',
				desc => 'Draw text with its baseline starting at the point.',
				params => [
					{ name => 'x', type => 'number', required => 1 },
					{ name => 'y', type => 'number', required => 1 },
					{ name => 'text', type => 'string', required => 1, max_len => 200 },
					{ name => 'colour', type => 'colour', default => '#000000' },
					{ name => 'size', type => 'number', min => 4, max => 400, default => 32, desc => 'Font size in pixels.' },
				],
			},
			{
				op   => 'layer',
				desc => 'Start a new layer for the operations that follow.',
				params => [
					{ name => 'name', type => 'string', max_len => 40, desc => 'The layer name; "AI: <prompt>" when omitted.' },
				],
			},
		],
		limits => { max_ops => 120, max_points => 4000, max_path_len => 4000, max_text_len => 200 },
	};
}

my %marker_ai_named_colours = (
	black  => '#000000', white  => '#ffffff', red    => '#e53935', orange => '#fb8c00',
	yellow => '#fdd835', green  => '#43a047', blue   => '#1e88e5', purple => '#8e24aa',
	pink   => '#d81b60', brown  => '#6d4c41', grey   => '#757575', gray   => '#757575',
);

sub _marker_ai_number {
	my ($v, $min, $max, $default) = @_;
	if (!defined $v || ref $v || $v !~ /\A\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)\s*\z/) {
		return $default;
	}
	$v = 0 + $v;
	$v = $min if defined $min && $v < $min;
	$v = $max if defined $max && $v > $max;
	return $v;
}

sub _marker_ai_colour {
	my ($v, $default) = @_;
	return $default unless defined $v && !ref $v && length $v;
	$v = "$v";
	$v =~ s/\A\s+|\s+\z//g;
	return $marker_ai_named_colours{lc $v} if exists $marker_ai_named_colours{lc $v};
	return $v if $v =~ /\A#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{4}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\z/;
	return $default;
}

# Pull the JSON object (or array) out of a model's reply, tolerating markdown
# fences and prose around it. Returns undef when there is none.
sub _marker_ai_json_extract {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	$text =~ s/```[a-zA-Z]*//g;
	my $start_obj = index($text, '{');
	my $start_arr = index($text, '[');
	my $start;
	if ($start_obj >= 0 && ($start_arr < 0 || $start_obj < $start_arr)) { $start = $start_obj; }
	elsif ($start_arr >= 0) { $start = $start_arr; }
	else { return undef; }
	my $open  = substr($text, $start, 1);
	my $close = ($open eq '{') ? '}' : ']';
	my ($depth, $in_str, $esc, $end) = (0, 0, 0, -1);
	my $len = length $text;
	for (my $i = $start; $i < $len; $i++) {
		my $ch = substr($text, $i, 1);
		if ($in_str) {
			if ($esc) { $esc = 0; }
			elsif ($ch eq '\\') { $esc = 1; }
			elsif ($ch eq '"') { $in_str = 0; }
			next;
		}
		if ($ch eq '"') { $in_str = 1; next; }
		if ($ch eq $open) { $depth++; }
		elsif ($ch eq $close) {
			$depth--;
			if ($depth == 0) { $end = $i; last; }
		}
	}
	return undef if $end < 0;
	return substr($text, $start, $end - $start + 1);
}

# Clamp a model's plan to the toolkit. Returns (\@ops, undef) or (undef, error).
# Every op is self-contained (no hidden brush state between ops), unknown ops
# and unknown keys are dropped, numbers are clamped to the canvas and the
# toolkit's ranges, and the total count and length are capped.
sub marker_ai_plan_validate {
	my ($plan, $width, $height) = @_;
	$width  = 816  unless defined $width  && $width  > 0;
	$height = 1056 unless defined $height && $height > 0;
	$width  = 4096 if $width  > 4096;
	$height = 4096 if $height > 4096;
	my $limits = &marker_ai_toolkit()->{'limits'};
	my $max_ops = $limits->{'max_ops'} || 120;
	my $max_points = $limits->{'max_points'} || 4000;
	my $raw_ops;
	if (ref $plan eq 'ARRAY') { $raw_ops = $plan; }
	elsif (ref $plan eq 'HASH' && ref $plan->{'ops'} eq 'ARRAY') { $raw_ops = $plan->{'ops'}; }
	else { return (undef, 'the drawing plan was not a JSON object with an "ops" list'); }
	return (undef, 'the drawing plan had no operations') unless scalar @{$raw_ops};
	my $pad = 64;
	my $max_x = $width + $pad;
	my $max_y = $height + $pad;
	my @ops;
	my $points_left = $max_points;
	foreach my $raw ( @{$raw_ops} ) {
		last if scalar(@ops) >= $max_ops;
		next unless ref $raw eq 'HASH';
		my $op = defined $raw->{'op'} && !ref $raw->{'op'} ? lc "$raw->{'op'}" : '';
		$op =~ s/\A\s+|\s+\z//g;
		next unless length $op;
		if ($op eq 'stroke') {
			my $pts = $raw->{'points'};
			next unless ref $pts eq 'ARRAY' && scalar @{$pts};
			my @clean;
			foreach my $p ( @{$pts} ) {
				last if scalar(@clean) >= 400 || $points_left <= 0;
				next unless ref $p eq 'ARRAY' && scalar(@{$p}) >= 2;
				my $x = _marker_ai_number($p->[0], -$pad, $max_x, undef);
				my $y = _marker_ai_number($p->[1], -$pad, $max_y, undef);
				next unless defined $x && defined $y;
				push @clean, [ $x + 0, $y + 0 ];
				$points_left--;
			}
			next unless @clean;
			my $tool = defined $raw->{'tool'} && !ref $raw->{'tool'} ? lc "$raw->{'tool'}" : 'pencil';
			$tool = 'pencil' unless grep { $_ eq $tool } qw(pencil brush spray blur);
			push @ops, {
				op      => 'stroke',
				points  => \@clean,
				tool    => $tool,
				colour  => _marker_ai_colour($raw->{'colour'}, '#000000'),
				size    => _marker_ai_number($raw->{'size'}, 1, 40, 8),
				opacity => _marker_ai_number($raw->{'opacity'}, 0, 1, 1),
				erase   => ($raw->{'erase'} && !ref($raw->{'erase'}) && $raw->{'erase'} ne '0' && lc("$raw->{'erase'}") ne 'false') ? 1 : 0,
			};
		}
		elsif ($op eq 'path') {
			my $d = defined $raw->{'d'} && !ref $raw->{'d'} ? "$raw->{'d'}" : '';
			$d =~ s/\A\s+|\s+\z//g;
			next unless length $d && length($d) <= 4000;
			next unless $d =~ /\A[0-9eE.,\sMmLlHhVvCcSsQqTtAaZz+\-]+\z/;
			next unless $d =~ /[MmLlCcSsQqTtAaHhVvZz]/ && $d =~ /\d/;
			my $stroke = '#000000';
			if (exists $raw->{'stroke'}) {
				if (!defined $raw->{'stroke'} || ref $raw->{'stroke'} || !length "$raw->{'stroke'}") { $stroke = undef; }
				else { $stroke = _marker_ai_colour($raw->{'stroke'}, undef); }
			}
			my $fill = defined $raw->{'fill'} && !ref $raw->{'fill'} && length "$raw->{'fill'}"
				? _marker_ai_colour($raw->{'fill'}, undef) : undef;
			next unless defined $stroke || defined $fill;
			my %clean = (
				op      => 'path',
				d       => $d,
				width   => _marker_ai_number($raw->{'width'}, 1, 100, 4),
				opacity => _marker_ai_number($raw->{'opacity'}, 0, 1, 1),
			);
			$clean{'stroke'} = $stroke if defined $stroke;
			$clean{'fill'} = $fill if defined $fill;
			push @ops, \%clean;
		}
		elsif ($op eq 'fill') {
			my $x = _marker_ai_number($raw->{'x'}, 0, $width, undef);
			my $y = _marker_ai_number($raw->{'y'}, 0, $height, undef);
			next unless defined $x && defined $y;
			push @ops, {
				op        => 'fill',
				x         => $x,
				y         => $y,
				colour    => _marker_ai_colour($raw->{'colour'}, '#000000'),
				tolerance => _marker_ai_number($raw->{'tolerance'}, 0, 255, 32),
			};
		}
		elsif ($op eq 'text') {
			my $x = _marker_ai_number($raw->{'x'}, 0, $width, undef);
			my $y = _marker_ai_number($raw->{'y'}, 0, $height, undef);
			my $text = defined $raw->{'text'} && !ref $raw->{'text'} ? "$raw->{'text'}" : '';
			$text =~ s/[\x00-\x1f\x7f]+/ /g;
			$text =~ s/\s+/ /g;
			$text =~ s/\A\s+|\s+\z//g;
			$text = substr($text, 0, 200);
			next unless defined $x && defined $y && length $text;
			push @ops, {
				op     => 'text',
				x      => $x,
				y      => $y,
				text   => $text,
				colour => _marker_ai_colour($raw->{'colour'}, '#000000'),
				size   => _marker_ai_number($raw->{'size'}, 4, 400, 32),
			};
		}
		elsif ($op eq 'layer') {
			my $name = defined $raw->{'name'} && !ref $raw->{'name'} ? "$raw->{'name'}" : '';
			$name =~ s/[\x00-\x1f\x7f]+/ /g;
			$name =~ s/\s+/ /g;
			$name =~ s/\A\s+|\s+\z//g;
			$name = substr($name, 0, 40);
			push @ops, { op => 'layer', name => $name };
		}
	}
	return (undef, 'the drawing plan had no drawable operations') unless @ops;
	# a plan that is only a layer is not a drawing
	return (undef, 'the drawing plan had no drawable operations')
		unless grep { $_->{'op'} ne 'layer' } @ops;
	return (\@ops, undef);
}

# The API reference the text model sees: rendered from marker_ai_toolkit() so
# the prompt and the validator can never disagree about a verb or a range.
sub marker_ai_toolkit_prompt {
	my ($width, $height) = @_;
	$width  = 816  unless defined $width  && $width  > 0;
	$height = 1056 unless defined $height && $height > 0;
	my $tk = &marker_ai_toolkit();
	my @tools;
	foreach my $o ( @{ $tk->{'ops'} } ) {
		my @parts;
		foreach my $p ( @{ $o->{'params'} } ) {
			my $d = $p->{'name'} . ': ' . ($p->{'type'} || 'string');
			$d .= ' any of ' . join(', ', @{ $p->{'values'} }) if ($p->{'type'} || '') eq 'enum' && ref $p->{'values'} eq 'ARRAY';
			$d .= ' ' . $p->{'min'} . '-' . $p->{'max'} if defined $p->{'min'} && defined $p->{'max'};
			$d .= ' (default ' . $p->{'default'} . ')' if defined $p->{'default'};
			$d .= ' (required)' if $p->{'required'};
			$d .= ' - ' . $p->{'desc'} if defined $p->{'desc'} && length $p->{'desc'};
			push @parts, $d;
		}
		push @tools, '- {"op":"' . $o->{'op'} . '"}: ' . $o->{'desc'} . ' Fields: {' . join('; ', @parts) . '}';
	}
	my $limits = $tk->{'limits'} || {};
	my $max_ops = $limits->{'max_ops'} || 120;
	my $max_points = $limits->{'max_points'} || 4000;
	return "You are drawing in Marker, a paint board. The canvas is $width by $height pixels; the origin (0,0) is the top left, x goes right, y goes down, and the background is transparent. You draw by returning a plan of operations that Marker runs one by one with its own tools.\n\n"
		. "The toolkit:\n" . join("\n", @tools) . "\n\n"
		. "Rules:\n"
		. "- Reply with one JSON object and nothing else: {\"ops\":[...]} (no prose, no markdown fences).\n"
		. "- Each operation is self-contained; colour is \"#rrggbb\" or one of: black, white, red, orange, yellow, green, blue, purple, pink, brown, grey.\n"
		. "- Draw inside the canvas leaving a small margin; centre the picture and make it fill the canvas nicely.\n"
		. "- At most $max_ops operations and $max_points points in total. Keep the picture simple and recognisable, made of a few confident strokes.\n"
		. "- Use a layer operation only when a part should sit on its own layer, such as a background.";
}

# The text-model twin of ai_image_edit: ask the given chat model for a drawing
# plan and return ($ops, undef) or (undef, error). One model is asked, never a
# cascade; the prompt and the chat layer's privacy filter do the same work as
# any other text call. When the model can see images and the page sent the
# current crop, it is attached as a reference so a request can build on what
# is already drawn.
sub ai_marker_draw {
	my ($data) = @_;
	$data ||= {};
	my $prompt = defined $data->{'prompt'} && !ref $data->{'prompt'} ? "$data->{'prompt'}" : '';
	$prompt =~ s/\A\s+|\s+\z//g;
	return (undef, 'no prompt') unless length $prompt;
	my $width  = int($data->{'width'}  || 0);
	my $height = int($data->{'height'} || 0);
	$width  = 816  if $width  < 1;   $width  = 4096 if $width  > 4096;
	$height = 1056 if $height < 1;   $height = 4096 if $height > 4096;
	my $model = defined $data->{'model'} && !ref $data->{'model'} ? "$data->{'model'}" : '';
	$model =~ s/\A\s+|\s+\z//g;
	return (undef, 'no drawing model is set (Configure, Plat, AI, Help guide)') unless length $model;

	# the plan already on the layer, when the person is asking for a change
	my $previous = $data->{'previous_ops'};
	if (defined $previous && !ref $previous && length $previous) {
		my $decoded = eval { decode_json($previous) };
		$previous = $decoded if !$@ && ref $decoded;
	}
	if (ref $previous eq 'HASH' && ref $previous->{'ops'} eq 'ARRAY') { $previous = $previous->{'ops'}; }
	my ($prev_ops) = (ref $previous eq 'ARRAY' && scalar @{$previous})
		? &marker_ai_plan_validate($previous, $width, $height) : (undef);

	my $sys = &marker_ai_toolkit_prompt($width, $height);
	my $content = $prompt;
	if ($prev_ops) {
		$content .= "\n\nThe current plan on the layer is:\n" . encode_json({ ops => $prev_ops })
			. "\nChange it for this request and return the complete revised list of operations.";
	}

	# the current drawing as a reference only for a model that can see pictures
	my %user_msg = ( role => 'user', content => $content );
	if (defined $data->{'image'} && !ref $data->{'image'} && length $data->{'image'}) {
		my $real = $model; $real =~ s/^[a-z][a-z0-9_]*://;
		my @caps = eval { &subs::ai_model_caps_by_name($real) } || ();
		if (grep { $_ eq 'vision' } @caps) {
			my $image = $data->{'image'};
			my $mime = $data->{'mime'} || 'image/png';
			if ($image =~ /\Adata:([^;,]+)?;base64,(.*)\z/s) {
				$mime = $1 if defined $1 && length $1;
				$image = $2;
			}
			$image =~ s/\s+//g;
			if (length($image) && $image =~ /\A[A-Za-z0-9+\/=]+\z/ && length($image) <= 16_000_000) {
				$user_msg{'images'} = [ { data => $image, mime => $mime } ];
				$user_msg{'content'} = "The attached picture is the current drawing on the canvas.\n\n" . $content;
			}
		}
	}

	my $thinking = '';
	$thinking = eval { &subs::ai_role_thinking_effective('help_assistant') };
	$thinking = '' unless defined $thinking && !ref $thinking;

	my ($parts, $err) = &ai_chat_parts($model, [ { role => 'system', content => $sys }, \%user_msg ], $thinking, 'help_assistant', {});
	return (undef, $err || 'the model returned nothing readable') if $err;
	my $text = join '', map { $_->{'text'} } grep { ($_->{'type'} || '') eq 'text' } @{$parts || []};
	return (undef, 'the model returned nothing readable') unless length $text;
	my $json = &_marker_ai_json_extract($text);
	return (undef, 'the model did not return a drawing plan') unless defined $json;
	my $plan = eval { decode_json($json) };
	return (undef, 'the drawing plan was not valid JSON') if $@ || !defined $plan;
	my ($ops, $verr) = &marker_ai_plan_validate($plan, $width, $height);
	return (undef, $verr) unless $ops;
	return ($ops, undef);
}

1;
