#!/usr/bin/perl
package subs;

# Name: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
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
use File::Temp qw(tempfile);
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $config;
our $database;
our $device;
our $gb;
our $log;
our %setting_memo;
our $setting_memo_on;

# Which of two matched rows survives: the explicit end, then notes, then the
# length closest to that side's configured duration, then the newer write. A
# true tie keeps the existing record (the target) rather than the renamed one.
sub name_change_history_prefer {
	my ($ra, $rb, $a_duration, $b_duration) = @_;
	my $a_explicit = defined $ra->{'stop'} ? 1 : 0;
	my $b_explicit = defined $rb->{'stop'} ? 1 : 0;
	return ($ra, $rb) if $a_explicit && !$b_explicit;
	return ($rb, $ra) if $b_explicit && !$a_explicit;
	return ($ra, $rb) if $ra->{'has_notes'} && !$rb->{'has_notes'};
	return ($rb, $ra) if $rb->{'has_notes'} && !$ra->{'has_notes'};
	if (defined $a_duration || defined $b_duration) {
		my $ad = defined $a_duration ? abs($ra->{'span'} - $a_duration) : 1e18;
		my $bd = defined $b_duration ? abs($rb->{'span'} - $b_duration) : 1e18;
		return ($ra, $rb) if $ad < $bd;
		return ($rb, $ra) if $bd < $ad;
	}
	my $at = 0 + ($ra->{'server_time'} || 0);
	my $bt = 0 + ($rb->{'server_time'} || 0);
	return ($ra, $rb) if $at > $bt;
	return ($rb, $ra) if $bt > $at;
	return ($rb, $ra);
}

sub name_change_history_row {
	my ($r) = @_;
	return undef unless $r;
	return {
		app => $r->{'app'}, rowid => $r->{'rowid'}, uuid => $r->{'uuid'}, type => $r->{'type'},
		start => $r->{'start'}, end => $r->{'end'}, span => $r->{'span'},
		start_label => &subs::iso_local($r->{'start'}),
		end_label => (defined $r->{'end'} ? &subs::iso_local($r->{'end'}) : 'open'),
	};
}

sub name_change_history {
	my ($app, $new_app) = @_;
	my $old_sessions = &subs::name_change_history_sessions($app);
	my $new_sessions = &subs::name_change_history_sessions($new_app);
	my $old = &subs::name_change_history_summary($app, $old_sessions);
	my $new = &subs::name_change_history_summary($new_app, $new_sessions);
	my $tol = 120000;   # two minutes: the same event recorded on two machines
	my $matches = &subs::name_change_history_greedy($old_sessions, $new_sessions, $tol);
	my @exact = grep { $_->{'category'} eq 'exact' } @{ $matches->{'pairs'} };
	my @near = grep { $_->{'category'} eq 'near' } @{ $matches->{'pairs'} };
	my $shared = &subs::name_change_history_cross_shared($old_sessions, $new_sessions, $tol);
	my $start_only = &subs::name_change_history_start_only($old_sessions, $new_sessions, $tol);
	my $total = $old->{'sessions'} + $new->{'sessions'};
	my $exact_n = scalar @exact;
	my $near_n = scalar @near;
	my $shared_n = scalar @{$shared};
	my $start_only_n = scalar @{$start_only};
	my $default = 'keep_all';
	$default = 'dedupe_exact' if $exact_n && !$near_n && !$shared_n && !$start_only_n;
	$default = 'flag' if $near_n || $shared_n || $start_only_n;
	my @options = (
		{ policy => 'keep_all', label => 'Keep both', sessions => $total, dropped => 0, flagged => $near_n + $shared_n + $start_only_n,
		  note => 'Nothing is removed; every row from both names survives under the new name.' },
		{ policy => 'dedupe_exact', label => 'Keep both, remove exact duplicates', sessions => $total - $exact_n, dropped => $exact_n, flagged => $near_n + $shared_n + $start_only_n,
		  note => 'Rows with the same start and end (within 1s) are removed; near matches are left for review.' },
		{ policy => 'intelligent', label => 'Merge duplicates (keep all unique)', sessions => $total - $exact_n - $near_n, dropped => $exact_n + $near_n, flagged => $shared_n + $start_only_n,
		  note => 'Exact and near duplicates are collapsed; shared-stop and start-only pairs are flagged, never dropped.' },
		{ policy => 'flag', label => 'Keep both, flag duplicates', sessions => $total, dropped => 0, flagged => $near_n + $shared_n + $start_only_n,
		  note => 'Nothing is removed; the panel lists the candidates for you to review later.' },
		{ policy => 'keep_old', label => 'Keep only ' . &subs::format_name($app), sessions => $old->{'sessions'}, dropped => $new->{'rows'}, flagged => 0, destructive => 1,
		  note => 'Keep the history of the app being renamed; drop the existing name\'s history. Settings still merge normally.' },
		{ policy => 'keep_new', label => 'Keep only ' . &subs::format_name($new_app), sessions => $new->{'sessions'}, dropped => $old->{'rows'}, flagged => 0, destructive => 1,
		  note => 'Keep the existing name\'s history; drop the renamed app\'s history. Settings still merge normally.' },
	);
	my @proposed;
	my $max = 30;
	my $add = sub {
		my ($kind, $keep, $drop, $other, $reason, $dstart, $dend) = @_;
		return if scalar @proposed >= $max;
		my $item = {
			kind => $kind, reason => $reason,
			keep => &subs::name_change_history_row($keep),
			drop => &subs::name_change_history_row($drop),
			other => &subs::name_change_history_row($other),
			dstart => $dstart, dend => $dend,
		};
		push @proposed, $item;
	};
	foreach my $pair ( @exact, @near ) {
		my ($keep, $drop) = &subs::name_change_history_prefer($pair->{'a'}, $pair->{'b'}, $old->{'configured_ms'}, $new->{'configured_ms'});
		$add->($pair->{'category'}, $keep, $drop, undef,
			($pair->{'category'} eq 'exact' ? 'same start and end' : 'start and end within 2m'),
			$pair->{'dstart'}, $pair->{'dend'});
	}
	foreach my $pair ( @{$shared} ) {
		$add->('shared-stop', $pair->{'a'}, undef, $pair->{'b'}, 'one stop closed both sessions; review', $pair->{'dstart'}, $pair->{'dstop'});
	}
	foreach my $pair ( @{$start_only} ) {
		$add->('start-only', $pair->{'a'}, undef, $pair->{'b'}, 'starts agree, ends do not; review', $pair->{'dstart'}, $pair->{'dend'});
	}
	return {
		old => $old,
		new => $new,
		options => \@options,
		default_policy => $default,
		pairs => { exact => $exact_n, near => $near_n, shared => $shared_n, start_only => $start_only_n },
		proposed => \@proposed,
		proposed_total => $exact_n + $near_n + $shared_n + $start_only_n,
	};
}

# Plan the rows a policy would drop, BEFORE the rename. The uuids are applied
# after the rename, under the unified name, so a peer that held the row under
# either old name receives a tombstone it can match.
sub name_change_history_plan {
	my ($app, $new_app, $policy) = @_;
	return { policy => $policy, drops => [], count => 0 } unless $policy && $policy ne 'keep_all' && $policy ne 'flag';
	my @drops;
	if ($policy eq 'keep_old' || $policy eq 'keep_new') {
		my $loser = $policy eq 'keep_old' ? $new_app : $app;
		my $rows = &subs::db_query('select rowid, uuid, type, timestamp, server_time from appointments where app = ?', $loser)->hashes || [];
		foreach my $r ( @{$rows} ) {
			next unless $r->{'uuid'};
			push @drops, { uuid => $r->{'uuid'}, server_time => $r->{'server_time'}, reason => 'keep one side' };
		}
	}
	elsif ($policy eq 'dedupe_exact' || $policy eq 'intelligent') {
		my $old_sessions = &subs::name_change_history_sessions($app);
		my $new_sessions = &subs::name_change_history_sessions($new_app);
		# both policies read the same 2m match set the summary used, so the count
		# the panel shows and the rows the plan drops always agree
		my $matches = &subs::name_change_history_greedy($old_sessions, $new_sessions, 120000);
		my $old_dur = &subs::name_change_history_duration($app);
		my $new_dur = &subs::name_change_history_duration($new_app);
		foreach my $pair ( @{ $matches->{'pairs'} } ) {
			next if $policy eq 'dedupe_exact' && $pair->{'category'} ne 'exact';
			my ($keep, $drop) = &subs::name_change_history_prefer($pair->{'a'}, $pair->{'b'}, $old_dur, $new_dur);
			next unless $drop && $drop->{'uuid'};
			push @drops, { uuid => $drop->{'uuid'}, server_time => $drop->{'server_time'}, reason => $pair->{'category'} };
		}
	}
	return { policy => $policy, drops => \@drops, count => scalar @drops };
}

sub name_change_history_apply_plan {
	my ($new_app, $plan) = @_;
	return 0 unless $new_app && $plan && $plan->{'drops'} && scalar @{ $plan->{'drops'} };
	my $dropped = 0;
	foreach my $row ( @{ $plan->{'drops'} } ) {
		next unless $row->{'uuid'};
		my $full = &subs::db_query('select file, source_uuid, server_time from appointments where app = ? and uuid = ?', $new_app, $row->{'uuid'})->hash;
		next unless $full;
		if (($full->{'file'} && length $full->{'file'}) || ($full->{'source_uuid'} && length $full->{'source_uuid'})) {
			if (defined &Manager::delete_app) {
				&Manager::delete_app($new_app, $row->{'uuid'}, ($full->{'server_time'} || $row->{'server_time'}), 'name merge');
			}
			else {
				&subs::records_tombstone($new_app, $row->{'uuid'});
			}
		}
		else {
			&subs::records_tombstone($new_app, $row->{'uuid'});
		}
		$dropped++;
	}
	&subs::log_writer('name merge ' . $new_app . ': policy=' . ($plan->{'policy'} || '') . ' dropped=' . $dropped) if $dropped;
	return $dropped;
}

sub toggle_event_is_older {
	# Whether this toggle event names an earlier moment than the state already
	# stored. A panel press, a slow HTTP relay and a queued appointment all reach
	# the settings layer at their own pace; the event's own timestamp, not its
	# arrival, is the last word. Compared on the row setting_setter replaces, so
	# a device-specific row is judged against itself. A seconds stamp is read as
	# seconds (an older board or caller), and an unstamped call is "now", never
	# older.
	my ($app, $timestamp, $dev, $subsetting) = @_;
	return 0 unless defined $app && defined $timestamp;
	return 0 unless $timestamp =~ /^\s*\d+(?:\.\d+)?\s*$/;
	my $event = $timestamp + 0;
	$event *= 1000 if $event > 0 && $event < 100000000000;
	return 0 unless $event > 0;
	$dev = &device_setter() unless defined $dev;
	my $prior = eval {
		&db_query('select timestamp from settings where app is ? and setting = ? and device is ? and subsetting is ? order by server_time desc limit 1', $app, 'toggle', $dev, $subsetting)->hashes->[0]
	};
	return 0 unless $prior && defined $prior->{'timestamp'};
	return 0 unless $prior->{'timestamp'} =~ /^\s*\d+(?:\.\d+)?\s*$/;
	my $stored = $prior->{'timestamp'} + 0;
	$stored *= 1000 if $stored > 0 && $stored < 100000000000;
	return $event < $stored ? 1 : 0;
}

sub event_time_ms {
	# A device's event stamp in milliseconds, or undef when it is not a moment.
	# A clockless board used to send " 0" (the Arduino String(double) pads to
	# width 2): a truthy string that survived every `||` fallback and wrote
	# appointments at 1970. Anything that is not a positive epoch is not a time;
	# the caller decides what "now" means. A seconds stamp is read as seconds,
	# like toggle_event_is_older.
	my ($value) = @_;
	return undef unless defined $value && $value =~ /^\s*\d+(?:\.\d+)?\s*$/;
	my $event = $value + 0;
	$event *= 1000 if $event > 0 && $event < 100000000000;
	return undef unless $event > 0;
	return $event;
}

# Settings that belong to the machine, not to its device class. A laptop and a
# table are both 'computer'; what Music last showed, searched for, shuffled or
# repeated is the machine's own view, as is whether it can see the archive
# drive. The signatorial is the identity that tells two computers apart, and it
# survives a restore of the database. Rows written before this rule, and rows
# from a peer that has not been taught it yet, stay keyed by the device class:
# they are the fallback when the machine has no row of its own.
sub setting_app_is_machine($app) {
	return 0 unless defined $app && length $app;
	return scalar grep { $_ eq $app } @gb::machine_setting_apps;
}

# Whether one setting belongs to the machine even though its app normally does
# not. The companion's switch and size are the screen's own, so they ride the
# signatorial while the rest of Health stays on the device class.
sub setting_is_machine($app, $setting) {
	return 1 if &setting_app_is_machine($app);
	return 0 unless defined $app && defined $setting;
	return scalar grep {
		ref $_ eq 'ARRAY' && defined $_->[0] && defined $_->[1]
			&& $_->[0] eq $app && $_->[1] eq $setting
	} @gb::machine_setting_pairs;
}

sub setting_machine_device() {
	my $signatorial = &signatorial_designer();
	return (defined $signatorial && length $signatorial) ? $signatorial : &device_setter();
}

# Whether a settings row's `device` names one machine rather than a device
# class. The merge used to relabel every peer row with the local class; a row
# carrying a signatorial is one machine's own and keeps its key across the wire.
sub setting_device_is_signatorial($device) {
	return 0 unless defined $device && length $device;
	return 0 if grep { $_ eq $device } @gb::device_types;
	return ($device =~ /^[0-9a-f]{16,64}$/i) ? 1 : 0;
}

# A person's own name is the key their own records are filed under: step_ingest
# and every self measure name the app unformat_name(my_name). A new spelling is
# therefore a rename of that app, not a new person. Walk the rows over with the
# same name_change the panel's rename uses, so the pedometer's steps and the rest
# of the history stay one set; a peer learns it from the name_change row this
# writes. The app the name was on keeps its uuid when it holds the history - the
# spelling the change gave birth to has a seeded uuid of its own, and two identity
# rows would let the newer shadow the one relationships point at. A built-in app
# is never moved.
sub person_name_rename {
	my ($from_name, $to_name, $opts) = @_;
	$opts ||= {};
	my $from_app = &subs::unformat_name($from_name);
	my $to_app = &subs::unformat_name($to_name);
	my %protected = map { $_ => 1 } @gb::protected;
	return 0 unless length $from_app && length $to_app && $from_app ne $to_app
		&& !$protected{$from_app} && !$protected{$to_app}
		&& (&subs::db_query('select 1 from appointments where app = ? limit 1', $from_app)->hashes->[0]
			|| &subs::db_query('select 1 from settings where app = ? limit 1', $from_app)->hashes->[0]);
	my $from_rows = &subs::db_query('select count(*) as n from appointments where app = ?', $from_app)->hash->{'n'} || 0;
	my $to_rows = &subs::db_query('select count(*) as n from appointments where app = ?', $to_app)->hash->{'n'} || 0;
	&subs::db_query('delete from settings where app = ? and setting = ?', $from_rows >= $to_rows ? $to_app : $from_app, 'uuid');
	my $pairs = &name_change_pairs($from_app, $to_app);
	my %choices;
	foreach my $pair ( @{$pairs} ) {
		$choices{ $pair->{'setting'} } = $pair->{'natural'} ? 'merge' : ($pair->{'prefer'} || 'new');
	}
	&name_change_apply($from_app, $to_app, \%choices) if scalar keys %choices;
	&setting_setter({ app => $from_app, setting => 'name_change', value => $to_app,
		timestamp => $opts->{'timestamp'}, source => $opts->{'source'} || 'panel' });
	return 1;
}

# The Studio's saved pedalboard and mastering-rack libraries are one library
# each for the house: a board or rack saved on one machine should appear on
# every machine. `studio` is otherwise a protected, machine-local app, so only
# these two settings are shared; `pedal_zoom` and every other studio row stay
# local.
sub studio_shared_setting($app, $setting) {
	return 0 unless defined $app && defined $setting;
	return ($app eq 'studio' && ($setting eq 'pedalboards' || $setting eq 'master_racks')) ? 1 : 0;
}

# The custom OpenAI-compatible endpoint list and each endpoint's API key are one
# answer for the house: an endpoint added on a laptop must reach the phone too.
# They land on the `all` device row; a legacy per-device row is the fallback until
# the next save writes the house row.
sub ai_house_setting($app, $setting) {
	return 0 unless defined $app && defined $setting;
	return 0 unless $app eq 'mail';
	return 1 if $setting eq 'ai_custom_endpoints';
	return 1 if $setting =~ /^custom_[a-z0-9_]+_key$/;
	return 0;
}

# An app setting that is one answer for the whole house, stored on the `all`
# device row: a local save lands there, so every reader must ask that row rather
# than the machine's own. The Configure controller writes these with
# device => 'all', and log_reader's appointment_display view reads them back
# from here, so a value chosen on one machine is the value every panel shows.
# A theme and a warranty belong to the appointment type, not the machine; the
# old Silence box and the sound profile are one house level; relationship and
# notification_devices are likewise house-wide. Keep this list with the writes.
sub house_app_settings {
	return [ qw(theme warranty relationship silence sound_profile notification_devices) ];
}

sub house_app_setting($setting) {
	return 0 unless defined $setting && length $setting;
	return scalar grep { $_ eq $setting } @{ &house_app_settings() };
}

# One library from two: an entry is its name, and the copy with the later event
# wins - `used` for a save, `deleted` for a tombstone. A delete outlives a stale
# copy of the same entry, so a machine that still holds the old library cannot
# put it back; saving the name again after the delete is a newer event and
# revives it. Entries are newest-first, the order the page draws. The same merge
# serves the saved pedalboards and the saved mastering racks: both are a list of
# named copies with a `used` stamp and a tombstone.
sub studio_pedalboards_merge($left, $right) {
	my @lists = grep { ref $_ eq 'ARRAY' } ($left, $right);
	return undef unless @lists;
	my %board;
	foreach my $list (@lists) {
		foreach my $entry ( @{$list} ) {
			next unless ref $entry eq 'HASH';
			my $name = (defined $entry->{'name'} && !ref $entry->{'name'}) ? $entry->{'name'} : '';
			next unless length $name;
			my $used = (defined $entry->{'used'} && !ref $entry->{'used'}
				&& $entry->{'used'} =~ /^\s*\d+(?:\.\d+)?\s*$/)
				? $entry->{'used'} + 0 : 0;
			my $deleted = (defined $entry->{'deleted'} && !ref $entry->{'deleted'}
				&& $entry->{'deleted'} =~ /^\s*\d+(?:\.\d+)?\s*$/)
				? $entry->{'deleted'} + 0 : undef;
			my $copy = { %{$entry}, name => $name, used => (defined $deleted ? ($used || $deleted) : $used) };
			if (defined $deleted) { $copy->{'deleted'} = $deleted; }
			else { delete $copy->{'deleted'}; }
			my $event = defined $deleted ? $deleted : $used;
			my $held = $board{$name};
			my $held_event = $held ? (defined $held->{'deleted'} ? $held->{'deleted'} : $held->{'used'}) : -1;
			if (!$held || $event > $held_event
				|| ($event == $held_event && defined $deleted && !defined $held->{'deleted'})) {
				$board{$name} = $copy;
			}
		}
	}
	return [ sort { ($b->{'used'} <=> $a->{'used'}) || ($a->{'name'} cmp $b->{'name'}) } values %board ];
}

# The scheduled audit cadences and their master switches are one answer for
# the whole house: the dispatcher is whichever machine is a server, so these
# must ride the `all` row rather than the writer's device class. Keep this
# list with the reads in Run.pm, GuideAudit.pm, PersonaAudit.pm, RefreshRate.pm
# and CodingToolsAudit.pm, and with the audit_cadence_house_wide backfill.
our %AUDIT_HOUSE_SETTING = map { $_ => 1 } qw(
	where_audit_cadence where_audit_enabled
	guide_audit_cadence guide_audit_enabled guide_audit_marker
	persona_audit_cadence persona_audit_enabled
	refresh_rate_cadence refresh_rate_enabled
	coding_tools_audit_cadence coding_tools_audit_enabled
);

sub setting_setter {
	%setting_memo = ();
	my $settings = shift;
	# a visibility or relationship change is read back by the same request
	&visibility_cache_clear() if (($settings->{'setting'} // '') =~ /^(?:visible|app_measures)$/);
	# a language change must be seen by the next page in this same worker
	&language_reset() if (($settings->{'setting'} // '') eq 'language');
	# A name reaches this gate from a form, a sync batch or the database, and a
	# caller behind a pre-unicode SQLite handle or an old worker can hand it as a
	# byte string. SQLite then reads those UTF-8 bytes as Latin-1 characters and
	# re-encodes them, so one three-byte mark becomes six bytes: the key doubled
	# on every save and a peer's row came back one layer longer on each merge
	# (the cascade that reached 1.5 MB). Decode once, here, where every settings
	# write meets. Only a defined value is touched: a window-state row with no
	# app must stay NULL, because the NULL-safe delete below keys on that.
	my $app = defined $settings->{'app'} ? &subs::text_chars($settings->{'app'}) : undef;
	my $original_app = $app;
	my $setting = $settings->{'setting'};
	my $subsetting = defined $settings->{'subsetting'} ? &subs::text_chars($settings->{'subsetting'}) : undef;
	my $value = $settings->{'value'};
	# A settings key is a name, not a payload: five indexes copy it, and one row
	# whose `app` was a whole document (6.3 MB, found 2026-11) grew the table's
	# indexes to ~800 MB and turned every setting_grabber into a flash read.
	# Refuse a key that long here, where every settings write meets, and say what
	# was refused so the caller can be found.
	if ((defined $app && length($app) > 100) || (defined $setting && length($setting) > 100)) {
		&subs::log_writer('setting_setter refused a name over 100 characters: app='
			. (defined $app ? length($app) : 'undef')
			. ' setting=' . (defined $setting ? substr($setting, 0, 40) : 'undef')
			. ' value=' . (defined $value ? length($value) : 'undef'));
		return;
	}
	my $timestamp = $settings->{'timestamp'} || &rightNow();
	my $browser_tab_id = $settings->{'browser_tab_id'};
	# A row arriving from a peer's snapshot is a mirror of a change that already
	# happened somewhere else. It must be written, but its side effects - a
	# websocket reload, a BLE toggle push, a task re-registration, a name-change
	# broadcast that opens the app window - belong to the machine where the
	# person made the change. Replaying them here is what opened Libro Chequing
	# on every machine and flipped jobs off during a merge.
	my $sync = $settings->{'sync'} ? 1 : 0;
	# A local write lands on this machine's own row. A peer replay keeps the
	# device it arrived with, so a peer's saved Music state is never relabelled
	# as ours.
	my $dev = $settings->{'device'};
	unless (defined $dev && length $dev) {
		$dev = (!$sync && &setting_is_machine($app, $setting)) ? &setting_machine_device() : &device_setter();
	}
	# A warranty is one value for the house (warranty_device), so a local write
	# lands on the house row every machine reads. A peer replay keeps the device
	# it arrived with, so an older build's per-device row cannot take the house
	# value over.
	$dev = &warranty_device() if !$sync && (($setting // '') eq 'warranty');
	# The Studio's pedalboard and mastering-rack libraries are one library each
	# for the house, so a local save lands on the house row every machine reads.
	# A peer replay keeps the device it arrived with, so an older build's
	# per-device row cannot take the shared library over.
	$dev = &warranty_device() if !$sync && &studio_shared_setting($app, $setting);
	# The custom OpenAI-compatible endpoints and their keys are one answer for
	# the house: an endpoint added on the laptop must reach the phone too.
	$dev = &warranty_device() if !$sync && &ai_house_setting($app, $setting);
	# The audit cadences are one answer for the whole house. The dispatcher is
	# elected by device class (a server), so a cadence saved on a computer must
	# land on the `all` row every machine reads rather than on the writer's own
	# class row, or the dispatcher keeps its default.
	$dev = &warranty_device() if !$sync
		&& ($app // '') eq '__president'
		&& $AUDIT_HOUSE_SETTING{ $setting // '' };
	# The library is a set of boards, not one opaque value. Merge this write into
	# the house row by board name and its own `used` stamp, so a stale page or an
	# older peer cannot replace a board saved on another machine with the list it
	# happened to be holding. A write that adds nothing is not repeated, which
	# keeps the sync digest quiet.
	if (&studio_shared_setting($app, $setting) && defined $value && !ref $value) {
		my $old = eval { &db_raw('select value from settings where app=? and device=? and setting=? order by cast(server_time as integer) desc limit 1', $app, &warranty_device(), $setting) };
		my $old_raw = ($old && ref $old eq 'ARRAY' && scalar @{$old}) ? $old->[0]->{'value'} : undef;
		my $old_list = defined $old_raw ? eval { decode_json($old_raw) } : undef;
		my $new_list = eval { decode_json($value) };
		my $merged = &studio_pedalboards_merge(
			(ref $old_list eq 'ARRAY' ? $old_list : undef),
			(ref $new_list eq 'ARRAY' ? $new_list : undef)
		);
		if ($merged) {
			my $encoded = encode_json($merged);
			my $old_encoded = (ref $old_list eq 'ARRAY') ? encode_json($old_list) : undef;
			if (defined $old_encoded && $old_encoded eq $encoded) {
				return { app => $app, timestamp => $timestamp, setting => $setting, value => $old_raw,
					device => $dev, browser_tab_id => $browser_tab_id };
			}
			$value = $encoded;
			$settings->{'server_time'} = &rightNow();
		}
		elsif (defined $old_raw && ref $new_list ne 'ARRAY') {
			# A malformed library never wipes a good one.
			return { app => $app, timestamp => $timestamp, setting => $setting, value => $old_raw,
				device => $dev, browser_tab_id => $browser_tab_id };
		}
	}
	my ($db,$database) = &database_grabber();
	my $server_time = $settings->{'server_time'} || &rightNow();

	# A person's own name is the key their own records are filed under:
	# step_ingest (and every self measure) names the app unformat_name(my_name),
	# so retyping the name would start a second app and a second history. Read the
	# name on record before the write below replaces it, then carry the app over.
	my $my_name_before;
	if (!$sync && ($app // '') eq 'me' && ($setting // '') eq 'my_name') {
		$my_name_before = &setting_grabber({ app => 'me', setting => 'my_name', device => $dev });
	}
	# The system theme this pick replaces, read before the write below lands:
	# a global theme override from before overrides were per-theme belongs to
	# it, so the appearance_theme branch can file it under that theme instead
	# of letting it follow the desk onto the next one.
	my $appearance_before;
	if (!$sync && ($app // '') eq 'misc' && ($setting // '') eq 'appearance_theme') {
		# this device's own row, not the cascade: the Misc route writes the
		# signatorial row and then the device row, and the second write must
		# still see the theme its own row is replacing
		$appearance_before = &setting_grabber({ app => 'misc', setting => 'appearance_theme', device => $dev });
	}
	if (($setting // '') eq 'toggle') {
		# Store the event on the manager's clock so the next comparison is honest;
		# a seconds stamp from an older caller is not a 1970 event.
		if ($timestamp =~ /^\s*\d+(?:\.\d+)?\s*$/ && $timestamp > 0 && $timestamp < 100000000000) {
			$timestamp = $timestamp * 1000;
		}
		# The newest event wins. Writers reach this gate late (a slow HTTP relay,
		# a queued appointment, an older peer snapshot), and applying an older one
		# flips the panel and the relay back to a state the person already left.
		# An equal stamp is allowed, so one movement's pre-press and its final
		# write both land. A peer replay ($sync) is left to the sync layer, which
		# already orders rows by server_time.
		if (!$sync && defined $settings->{'timestamp'} && &toggle_event_is_older($app, $timestamp, $dev, $subsetting)) {
			&subs::log_writer('toggle write refused as older: ' . $app . ' ' . $value . ' @' . $timestamp);
			return { app => $app, timestamp => $timestamp, setting => $setting, value => $value,
				device => $dev, browser_tab_id => $browser_tab_id, refused => 1 };
		}
	}
	if ($setting eq 'name_change') {
		$value = &subs::unformat_name($value);
		&db_update('appointments', { account => $value, server_time => $server_time }, { account => $app });
		&db_update('appointments', { project => $value, server_time => $server_time }, { project => $app });
		&db_update('appointments', { manufacturer => $value, server_time => $server_time }, { manufacturer => $app });
		&db_update('appointments', { app => $value, server_time => $server_time }, { app => $app });
		&db_update('settings', { app => $value, server_time => $server_time }, { app => $app });

		foreach my $ex ( qw/model option subcategory option_category/ ) {
			&db_update($ex, { name => $value }, { name => $app });
		}


		my ($db,$database,$sql) = &database_grabber();
		my $tables = join ' ', map { $_->[0] } @{ $db->query(q{select name from sqlite_master where type='table' and name not like 'sqlite_%' order by name})->arrays };
		my @u = sort split ' ', $tables;
		foreach my $t ( @u ) {
			# a rename is a fact about the app, not about history: the sync log is
			# the record of deletions already made and must keep its own names, and a
			# cache is a rendered view of the app rather than a row about it. Moving a
			# cached wrapper or header onto the target would leave two views beside
			# one name - one of them the empty state the target had - and a lookup can
			# only return one of them. Drop both below instead.
			next if $t eq 'sync_log' || $t eq 'cache';
			if (eval { $db->query('select app from ' . $t . ' limit 1') } ) {
				&db_update($t, { app => $value, server_time => $server_time }, { app => $app });
			}
			else {

			}
		}
		# The rows are under the new name now, and neither app's cached wrapper or
		# header describes the merged view. Drop both, then draw the header the
		# merge left: a peer learns the rename through sync and has no close/open
		# frame of its own, so this is the only redraw it gets, and the origin's open
		# window must not be served the wrapper it had before the rows moved.
		if ($value ne $app) {
			foreach my $cached_app ( $app, $value ) {
				&cache_delete({ app => $cached_app, context => 'template' });
				&cache_delete({ app => $cached_app, context => 'header' });
			}
			# a failed render must not lose the rename itself
			eval { &subs::appt_header_printer({ app => $value, timestamp => &subs::rightNow() }); };
			&Websocket::send('tab', { console => &Websocket::console_command('calculator') });
		}
		unless ($sync) {
			&Websocket::send('server', { console => &Websocket::console_command('closeButton', &subs::html_name($app)), timestamp => $timestamp });
			&Websocket::send('server', { console => &Websocket::console_command('appointmentGrabber', $value, $timestamp, 'ws')});
		}
		$app = $value;
	}
	if ($setting eq 'pos') {
		&subs::manufacturer_grabber();
		my $old_settings = &subs::settings_grabber({ app => $app });
		my $own_uuid = $old_settings->{'uuid'} || '';
		my $old_sc = &subs::db_query('select * from settings where app=? and setting like ? escape ?', $app, 'sc\_%', '\\')->hashes;

		foreach my $os ( @{$old_sc} ) {

			my $osc = eval { return decode_json $os->{'value'} } || [];
			foreach my $sc ( @{ &sc_list_clean($osc, undef, undef) } ) {
				my $set = &subs::settings_grabber({ uuid => $sc });
				next unless $set && $set->{'app'} && $set->{'app'} ne $app;
				# the member's own uuid never belongs in its own list, and a list
				# must not carry the same uuid twice - an unguarded push in this
				# hook is how a stale list grew by one copy per pos change
				my $raw = eval { return decode_json $set->{'sc_' . $old_settings->{'pos'}} } || [];
				my $otsc = &sc_list_clean($raw, $set->{'uuid'}, undef);
				my @without = grep { $_ ne $own_uuid } @{$otsc};
				if (scalar @without != scalar @{$raw}) {
					&subs::setting_setter({ app => $set->{'app'}, setting => 'sc_' . $old_settings->{'pos'}, value => encode_json \@without });
				}
				my $ntsc = &sc_list_clean(eval { return decode_json $set->{'sc_' . $value} } || [], $set->{'uuid'}, undef);
				if (length $own_uuid && !grep { $_ eq $own_uuid } @{$ntsc}) {
					push @{$ntsc}, $own_uuid;
					&subs::setting_setter({ app => $set->{'app'}, setting => 'sc_' . $value, value => encode_json $ntsc });
				}
			}
		}
	}
	if (($setting eq 'pos' || $setting eq 'mab') && !$sync) {
		&Websocket::send('tab', { console => &Websocket::console_command('configurationReloader', $app)});
	}
	if ($setting eq 'phone') {
		$value =~ s/\D+//gi;
	}
	if ($setting eq 'web' && !$sync) {
		if ($value =~ /[0-9A-Za-z]/) {
			&Websocket::send('server', { console => &Websocket::console_command('setAppAct', $app, $value)});
		}
		else {
			&Websocket::send('server', { console => &Websocket::console_command('setAppAct', $app, '')});
		}
	}
	if ($setting eq 'colour' || $setting eq 'name_change' || $setting eq 'mab') {
		# The Relational board reads the settings rows directly; there is no
		# rendered bucket to drop here any more.
	}
	if ($setting eq 'toggle' && ($settings->{'source'} || '') eq 'panel' && !$sync) {
		# The panel has already written the new value. Pass it through: with no
		# state, embedded_toggle treats each output as a fresh toggle, reads the
		# value back and inverts it, so one click flipped the app (and every
		# relay/LED wired to it) once per output instead of setting them all to
		# the state the person just chose.
		&intelligent_automation_toggle({ app => $app, 'state' => $value, timestamp => $timestamp });

	}
	if ($setting eq 'toggle' && !$sync) {
		# The wrapper draws this enabler through icon_path, so the pushed update has
		# to as well: the /images/decipherable on/off pictures are only the fallback,
		# and pushing them here dropped a started or stopped appointment back to the
		# hand-drawn glyphs whatever set was showing.
		my $toggle_src = &icon_path($value, '/images/decipherable/' . $value . '.png');
		my $toggle_style = ($value eq 'on')
			? 'background-color:green;border-color:green;box-shadow:0 0 8px 2px green;'
			: 'background-color:#555555;border-color:#555555;opacity:0.45;filter:grayscale(1);';
		&Websocket::send('tab', { console => &Websocket::console_command('setToggle', $app, $value, $toggle_src, $toggle_style)});
		&subs::watch_toggle_pusher({ app => $app, value => $value, exclude_chip => $settings->{'source_chip_id'}, timestamp => $timestamp });
	}
	if ($setting eq 'site_type') {
		&subs::db_delete('cache', { context => 'navigation_information' });
	}

	if ($setting eq 'uuid') {
		# db_select answers nothing when it cannot reach the database at all (a
		# worker that has just started, a store being replaced). That is not a
		# row: read it defensively so a settings write never turns a missing
		# handle into a die, and say so rather than writing a silent replacement.
		my $s_old = eval { &db_select('settings', undef, { app => $app, setting => $setting, device => $dev }) };
		&subs::log_writer('setting_setter: uuid read found no database (app=' . (defined $app ? $app : 'undef') . ')')
			unless $s_old;
		my $old = $s_old ? eval { $s_old->hashes->[0] } : undef;
		if (ref $old eq 'HASH' && $old->{'value'}) {
			return { app => $app, timestamp => $timestamp, setting => $setting, value => $old->{'value'}, device => $dev, browser_tab_id => $browser_tab_id };
		}
	}

	# A theme override belongs to the theme in charge when it was chosen: file
	# it under that theme's slug (the subsetting), so the choice is remembered
	# for that theme when it returns and does not dress the theme that
	# replaced it. A peer replay keeps the subsetting its row arrived with.
	if (!$sync && ($app // '') eq 'misc' && !(defined $subsetting && length $subsetting)
		&& grep { $_ eq ($setting // '') } qw(texture_override icon_set_override cursor_set_override corner_override)) {
		my $bundle = eval { &active_theme_bundle() };
		my $slug = (ref $bundle eq 'HASH') ? ($bundle->{'slug'} // '') : '';
		$subsetting = &theme_canonical($slug) if length $slug;
	}

	# A row is keyed by (app, setting, device, subsetting). The delete that clears the
	# previous row used '=', so an undef in ANY key column matched nothing (SQL
	# 'x = NULL' is never true): every write left its predecessor behind and cost/…
	# piled up duplicate rows (342 groups on one machine), and a window-state save
	# whose app was missing (the 'tab' frames push scrollTop/jopen with no app) kept
	# adding a fresh app-null row. 'is' is NULL-safe - two NULLs compare equal,
	# anything else as '=' - so every key column clears properly.
	my $old_set = eval { &db_query('delete from settings where app is ? and setting is ? and device is ? and subsetting is ?', $app, $setting, $dev, $subsetting) };
	# A row a panel writes is a choice, even when the value equals a born
	# default (navigation 'none' is the one that matters): mark it 'no' so the
	# merge lets it replace another machine's value. A born default is 'yes';
	# a row from an older build carries no mark and is judged by its value.
	my $seed = $settings->{'seed'};
	$seed = 'no' if !defined $seed && (($settings->{'source'} // '') eq 'panel');
	my $row = {
		app => $app,
		timestamp => $timestamp,
		setting => $setting,
		value => $value,
		server_time => $server_time,
		device => $dev,
		browser_tab_id => $browser_tab_id,
		uuid => $settings->{'uuid'} || &random_string_creator(25),
		subsetting => $subsetting
	};
	$row->{'seed'} = $seed if defined $seed;
	&db_insert('settings', $row);

	# A new spelling of the person's own name is a rename of the app their
	# records live under, not a second person.
	&person_name_rename($my_name_before, $value, { timestamp => $timestamp, source => 'panel' })
		if defined $my_name_before;
	if ($setting eq 'colour') {
		# the dark-theme face follows the colour it belongs to; a peer replay keeps
		# whatever dark_colour row arrives with its own snapshot instead
		my $dark_colour = &dark_colour_for($value);
		if (!$sync && defined $dark_colour && length $dark_colour) {
			my $old_dark = &setting_grabber({ app => $app, setting => 'dark_colour', device => $dev });
			unless (defined $old_dark && lc($dark_colour) eq lc($old_dark)) {
				&setting_setter({ app => $app, setting => 'dark_colour', value => $dark_colour, device => $dev, silent => 'yes', sync => $sync });
			}
		}
		unless ($settings->{'silent'} eq 'yes') {
			&Websocket::send('server', { console => &Websocket::console_command('jawnosApptColourSet', $app, $value, $dark_colour)}) unless $sync;
			# refresh the stored clothesline so the manager view picks up the new colour
			&hang_to_dry();
		}
	}
	elsif ($setting eq 'dark_colour') {
		unless ($settings->{'silent'} eq 'yes') {
			&Websocket::send('server', { console => &Websocket::console_command('jawnosApptDarkColourSet', $app, $value)}) unless $sync;
			&hang_to_dry();
		}
	}
	elsif ($setting eq 'icon_set') {
		# invalidate the shared caches across all workers
		&icon_set_forget();
		&cache_delete({ app => '__president', context => 'config' });
		&cache_delete({ app => 'me', context => 'pseudonyms' });
		&cache_delete({ context => 'template' });
		&cache_delete({ context => 'header' });
		&Websocket::send('server', { console => &Websocket::console_command('jawnosReloadIcons')}) unless $sync;
	}
	elsif ($setting eq 'manager_background_colour') {
		# the desktop's dark/light line moved, and with it which cut of the icon
		# set every render should ask for
		&icon_set_forget();
		&cache_delete({ app => '__president', context => 'config' });
		&cache_delete({ context => 'template' });
		&cache_delete({ context => 'header' });
		# every open manager on every machine repaints: the same bundle push a
		# theme change uses, so the paint, the icon cut and the surfaces cross
		# the line together instead of only the window that made the change
		&appointment_theme_push() unless $sync;
	}
	elsif ($setting eq 'appearance_theme') {
		# the whole dressing changed: paint, glyphs, cursor, material and face. Every
		# worker must forget its memo, and every open manager re-paints now.
		&icon_set_forget();
		&cache_delete({ app => '__president', context => 'config' });
		&cache_delete({ context => 'template' });
		&cache_delete({ context => 'header' });
		# Overrides are remembered per theme, so picking a theme hands the desk
		# that theme's own remembered choices, or its defaults where it has
		# none. The exception is a global override row written before
		# overrides were per-theme: it belongs to the theme this pick replaces,
		# so file it under that theme's slug and clear the global row. The
		# theme being picked then wears its own dressing instead of the last
		# theme's customization, and picking the old theme back restores it.
		# (This also retires the old corner-only clearing, which threw the
		# customization away outright.)
		if (!$sync && defined $appearance_before && length $appearance_before) {
			my $previous = &theme_canonical($appearance_before);
			my %filed;
			foreach my $override_device ( $dev, &signatorial_designer() ) {
				next unless defined $override_device && length $override_device && !$filed{$override_device}++;
				foreach my $override_setting ( qw(texture_override icon_set_override cursor_set_override corner_override) ) {
					my $legacy_rows = eval {
						&db_query(
							"select value from settings where app = 'misc' and setting = ? and device = ? and subsetting is null order by server_time desc limit 1",
							$override_setting, $override_device
						)->hashes
					} || [];
					next unless scalar @{$legacy_rows};
					my $legacy = $legacy_rows->[0]->{'value'};
					next unless defined $legacy && length $legacy;
					my $already = &setting_grabber({ app => 'misc', setting => $override_setting, device => $override_device, subsetting => $previous });
					# sync marks these as follow-on writes: the push below
					# carries the effective dressing once, not once per row
					unless (defined $already) {
						&setting_setter({
							app => 'misc', setting => $override_setting, value => $legacy,
							device => $override_device, subsetting => $previous,
							timestamp => $timestamp, sync => 1
						});
					}
					&setting_setter({
						app => 'misc', setting => $override_setting, value => '',
						device => $override_device, timestamp => $timestamp, sync => 1
					});
				}
			}
		}
		&appointment_theme_push() unless $sync;
	}
	elsif ($setting eq 'icon_set_override' || $setting eq 'texture_override' || $setting eq 'corner_override' || $setting eq 'cursor_set_override' || $setting eq 'cursor_set' || $setting eq 'cursor_size') {
		# an explicit choice on top of the active theme: the effective icon set,
		# material, corner or cursor moved, so the memo, the rendered pages and
		# every open manager follow. The push carries the effective values, not
		# the theme's defaults. cursor_set is the same push for a desk with no
		# theme in charge, where the Misc choice is the effective one.
		&icon_set_forget();
		&cache_delete({ app => '__president', context => 'config' });
		&cache_delete({ context => 'template' });
		&cache_delete({ context => 'header' });
		&appointment_theme_push() unless $sync;
	}
	elsif ($setting eq 'ci') {
		# The panel's open circumstance is rendered into the centre view. The
		# template cache kept the closed panel (an empty ci) for its ten-day
		# warranty, so reopening a window never saw that the light was left open.
		&cache_delete({ app => $app, context => 'template' });
		&cache_delete({ app => $app, context => 'header' });
	}
	elsif ($setting eq 'tasks' && !$sync) {
		&subs::task_checker($app, $browser_tab_id);
	}
	# these run after the new value is the one on record: the schedule is built
	# from what the settings say, not from what they said
	if (($setting eq 'nightly_evaluation_days' || $setting eq 'evaluation_cadence') && !$sync) {
		# the cadence or the days changed under a standing wish: the schedule follows
		&subs::evaluation_schedule_arrange($app) if $app;
	}
	if ($setting eq 'evaluation_machine' && !$sync) {
		# the machine changed: this queue follows right away, the other machines
		# when boot or their next settings sync brings them the change
		&subs::nightly_evaluation_reconcile();
	}
	if ($setting eq 'alarm' && !$sync && $app) {
		# the appointment panel's Alarm box: turning it on (or off) moves the app's
		# single automatic Clock alarm right away, without waiting for the next
		# appointment write
		eval { &clock_appointment_sync({ app => $app }); };
	}
	# A device's time zone is its own: the taskbar, the handheld and an evaluation
	# running on that machine read that device's row. Only the current machine's
	# row sets the operating system's clock, so picking the server's zone on a
	# laptop never moves the laptop. A peer replay is not a local pick; a refusal
	# (no root, no sudo -n) rides back to the caller so a page can say the box did
	# not change.
	my $zone_os;
	if (!$sync && ($setting // '') eq 'clock_timezone' && defined $value && length $value && $value ne 'local'
		&& (($dev // '') eq (&device_setter() // ''))) {
		$zone_os = eval { &subs::clock_zone_apply($value) };
	}
	return { app => $app, timestamp => $timestamp, setting => $setting, value => $value, device => $dev,
		browser_tab_id => $browser_tab_id, ($zone_os ? (timezone_os => $zone_os) : ()) };
}

sub setting_grabber {
	my $settings = shift;
	if ($settings->{'uuid'}) {
		my $s = &subs::db_select_simple('settings', undef, { value => $settings->{'uuid'}, setting => 'uuid', subsetting => $settings->{'subsetting'} })->hashes->[0];
		$settings->{'app'} = $s->{'app'};
	}

	# decode a byte-string name once, exactly as the write gate does: a caller
	# that hands the row back as bytes must find the character-keyed row, or its
	# read looks like a missing app and the automatic uuid below forks the app
	my $app = defined $settings->{'app'} ? &subs::text_chars($settings->{'app'}) : undef;
	# the query below is built from this hash, so carry the decoded form into it
	$settings->{'app'} = $app;
	my $device_defined = 0;
	$device_defined = 1 if $settings->{'device'};
	# A warranty is one value for the house, so ask the house row first. A legacy
	# per-device row is only the fallback, so a machine that has not been migrated
	# still answers with what it used to hold.
	my $warranty_house = (($settings->{'setting'} // '') eq 'warranty' && !$device_defined);
	# The Studio's pedalboard and mastering-rack libraries are one library each
	# for the house, like a warranty, so a read with no device of its own asks
	# the house row.
	my $studio_house = (&studio_shared_setting($app, $settings->{'setting'}) && !$device_defined);
	my $ai_house = (&ai_house_setting($app, $settings->{'setting'}) && !$device_defined);
	my $machine = (!$device_defined && !$warranty_house && !$studio_house && !$ai_house && &setting_is_machine($app, $settings->{'setting'}));
	$settings->{'device'} = $settings->{'device'} || ($machine ? &setting_machine_device() : &device_setter());
	$settings->{'device'} = &warranty_device() if $warranty_house || $studio_house || $ai_house;
	my $returner;
	# benign and settings are parameters of this sub, not columns of the settings
	# table; riding into the where clause they made the select die with 'no such
	# column: "benign"', and the eval below swallowed the answer with it
	my $params = { %{$settings} };
	delete @{$params}{qw/benign settings/};
	# The first read after the upgrade has no machine row yet. Fall back to the
	# device-class row until one is written, so the window keeps what it showed
	# rather than snapping to an empty default. A row that exists with a blank
	# value is a real answer (an empty search), so only a missing row falls back.
	if ($machine && (($settings->{'device'} // '') ne (&device_setter() // ''))) {
		my $probe = eval { &db_select_simple('settings', ['value'], $params) };
		my $rows = $probe ? $probe->hashes : [];
		unless (scalar @{$rows}) {
			$settings->{'device'} = &device_setter();
			$params->{'device'} = &device_setter();
		}
	}

	# request-scoped memo: the same scalar answer is recomputed zero times per
	# request. A worker handles one request at a time, so this is private to it.
	# colour is excluded (a blank one is filled from the theme) and any settings
	# write flushes the whole memo.
	my $memo_key;
	if ($setting_memo_on && (($params->{'setting'} // '') ne 'colour')) {
		$memo_key = join "\x1f", $app // '', map { "$_=" . ($params->{$_} // '') } sort keys %{$params};
		return $setting_memo{$memo_key} if exists $setting_memo{$memo_key};
	}

	if (my $q = eval { return &db_select_simple('settings', ['value'], $params) }) {
		my $list = $q->hashes;

		if (scalar @{$list} > 1) {
			$returner = $list->[-1]->{'value'};
		}
		else {
			$returner = $list->[0]->{'value'};
		}
	}
	if (($warranty_house || $studio_house || $ai_house) && !(defined $returner && length $returner)) {
		# an older build stored these per device; read this device's row until
		# the house one has been written
		my $legacy_setting = $warranty_house ? 'warranty' : $settings->{'setting'};
		my $legacy = eval { &db_select_simple('settings', ['value'], { app => $app, setting => $legacy_setting, device => &device_setter() }) };
		if ($legacy) {
			my $rows = $legacy->hashes;
			$returner = $rows->[-1]->{'value'} if scalar @{$rows};
		}
	}
	# A folder setting is this machine's own. A snapshot restored from a machine
	# that is not like this one can carry a path this platform cannot use - an
	# Android /sdcard path on a laptop - so hand the caller the conventional local
	# folder instead of a path that would fail on every capture. A path this
	# machine can use is returned untouched. Match the name here rather than
	# calling the File helper: setting_grabber is used while tests hold local
	# cache mocks, and loading the File domain on every misc setting would
	# redefine those globs after the mock. The helper keeps the same list.
	if (($app // '') eq 'misc'
		&& ($settings->{'setting'} // '') =~ /^(?:photo|video|rec|music|document|scan|download)_location$/) {
		$returner = &subs::folder_location($settings->{'setting'}, $returner);
	}
	if (defined $settings->{'setting'} && $settings->{'setting'} eq 'colour' && !$settings->{'benign'}) {
		# Only fill in a colour that was never set. Re-picking one that is already
		# there is what repainted every appointment whenever the theme changed;
		# the button in configure/misc_setting_list does that on purpose instead.
		$returner = &theme_colour_for_app($app, $returner, $settings->{'device'}) unless (length $returner);
	}
	$setting_memo{$memo_key} = $returner if defined $memo_key;
	return $returner;
}

# The tarot draw lists are one list for the house, stored on the settings row
# with device 'all'. A house from before that has only per-device rows: read this
# device's row until a draw writes the house one, so the old list carries over
# instead of disappearing. Names an early build escaped with terminal_name are
# unescaped here, where every reader meets them.
sub cards_list {
	my ($setting) = @_;
	return [] unless defined $setting && length $setting;
	my $raw = &setting_grabber({ app => 'cards', setting => $setting, device => &warranty_device() });
	if (!defined $raw || !length $raw) {
		$raw = &setting_grabber({ app => 'cards', setting => $setting });
	}
	return [] unless defined $raw && length $raw;
	my $list = eval { return decode_json $raw } || [];
	return [] unless ref $list eq 'ARRAY';
	foreach my $entry ( @{$list} ) {
		next unless ref $entry eq 'HASH';
		next unless ref $entry->{'cards'} eq 'ARRAY';
		$entry->{'cards'} = [ map { (my $name = $_) =~ s/\\(.)/$1/g; $name } @{$entry->{'cards'}} ];
	}
	return $list;
}

# A draw list is a house fact, so the write lands on the row every machine reads.
# The first write of a house that still has per-device rows seeds the house row
# from all of them, so no device's draws are lost when the list becomes one.
sub cards_list_write {
	my ($setting, $list) = @_;
	return unless defined $setting && length $setting && ref $list eq 'ARRAY';
	my $house_raw = &setting_grabber({ app => 'cards', setting => $setting, device => &warranty_device() });
	unless (defined $house_raw && length $house_raw) {
		$list = &cards_list_merge($setting, $list);
	}
	my $json = eval { return encode_json $list } || '[]';
	&setting_setter({ app => 'cards', setting => $setting, device => &warranty_device(), value => $json });
	return 1;
}

# One list from every device row for a setting: newest first, one copy of a
# draw, capped at the forty the app keeps.
sub cards_list_merge {
	my ($setting, $list) = @_;
	my @all = @{ ref $list eq 'ARRAY' ? $list : [] };
	my $rows = eval { return &db_select_simple('settings', ['value'], { app => 'cards', setting => $setting }) };
	if ($rows) {
		foreach my $row ( @{ $rows->hashes } ) {
			my $decoded = eval { return decode_json($row->{'value'}) } || [];
			push @all, @{$decoded} if ref $decoded eq 'ARRAY';
		}
	}
	my (%seen, @merged);
	foreach my $entry ( @all ) {
		next unless ref $entry eq 'HASH';
		if (ref $entry->{'cards'} eq 'ARRAY') {
			$entry->{'cards'} = [ map { (my $name = $_) =~ s/\\(.)/$1/g; $name } @{$entry->{'cards'}} ];
		}
		my $key = join '|', ($entry->{'timestamp'} // ''), ($entry->{'title'} // ''),
			join(',', @{ ref $entry->{'cards'} eq 'ARRAY' ? $entry->{'cards'} : [] });
		next if $seen{$key}++;
		push @merged, $entry;
	}
	@merged = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @merged;
	splice @merged, 40;
	return \@merged;
}

# A misc setting as this device should read it. The order is the machine's own
# row (its signatorial, the panel's Me tab), then the device class it inherited
# (computer, mobile, server ...), then the house-wide 'all' row. The class row
# used to be read first, so a value chosen under Me could never shadow it and a
# per-device choice did not stick. An explicit device may be named, for the
# panel asking after a tab that is not this one; a named machine still falls
# back to its class, while a named class only falls through to 'all'.
sub misc_setting {
	my $setting = shift;
	my $explicit = shift;
	return undef unless defined $setting && length $setting;
	my (@order, %seen);
	if (defined $explicit && length $explicit) {
		push @order, $explicit;
		if (&setting_device_is_signatorial($explicit)) {
			my $class = &device_setter();
			push @order, $class if defined $class && length $class && $class ne $explicit;
		}
	}
	else {
		my $machine = &signatorial_designer();
		my $class = &device_setter();
		push @order, $machine if defined $machine && length $machine;
		push @order, $class if defined $class && length $class;
	}
	push @order, 'all';
	foreach my $device (@order) {
		next if $seen{$device}++;
		my $value = &setting_grabber({ app => 'misc', setting => $setting, device => $device });
		return $value if defined $value && length $value;
	}
	return undef;
}

# The value a setting reads with the misc_setting cascade (this machine's
# signatorial row, then its device class, then the house 'all' row), for any
# app, plus the device row it came from. An explicit device narrows the
# cascade to that row and 'all'. Unset everywhere is undef, never a guess -
# the JSON route and the guide's reading of settings both go through here,
# because the plain setting_grabber route reads the class row only and so
# misses signatorial writes and house-wide values.
sub setting_read_cascade {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $app = $opts->{'app'};
	my $setting = $opts->{'setting'};
	return undef unless defined $app && length $app && defined $setting && length $setting;
	my (@order, %seen);
	my $push = sub { push @order, $_[0] if defined $_[0] && length $_[0] && !$seen{$_[0]}++ };
	if (defined $opts->{'device'} && length $opts->{'device'}) {
		$push->($opts->{'device'});
		$push->('all') if $opts->{'device'} ne 'all';
	}
	else {
		my $sig = eval { &signatorial_designer() };
		$push->($sig);
		$push->(&device_setter());
		$push->('all');
	}
	foreach my $device (@order) {
		my $value = eval { &setting_grabber({ app => $app, setting => $setting, device => $device }) };
		next unless defined $value;
		return { value => $value, device => $device } if length "$value";
	}
	return undef;
}

# ---- wallpaper -------------------------------------------------------------
# The desk's wallpaper is one misc setting per device:
#   (unset) or theme      the active theme's own wallpaper (plain when it has none)
#   plain                 the theme's own paint
#   shuffle               a picture that changes every wallpaper_timeout seconds
#   landscape:<file>      one of the stills in the wallpaper manifests
#   house:<uuid>          one entry of the marker/backgrounds catalog
# The stills come from three manifests: the CC0 landscapes that also feed the
# screensaver's slideshow, the free-licensed photographs staged under
# public/images/wallpapers/photos (buildings, people, cityscapes, underwater,
# animals, astronomy, paintings, cartoons, technology), and the house's own
# generated art (public/images/wallpapers). All three feed the Display app's
# picker and the desk's painter, so a tile and the picture it applies can never
# disagree. Each entry carries a `group` (landscape, photo or art), a `category`
# for the picker's collapsible sections, and a `tone` (light or dark) so a
# theme's dark cut can name a dark picture and a shuffle can keep to the theme's
# own tone. An entry that names no tone keeps '', which asks the backdrop painter
# to sample the picture rather than assume a daylight scene.
our $wallpaper_dir = '/images/screensavers/landscapes/';

# The tree holding the manifest. A packaged install answers from install_dir;
# a checkout and the test suite run from the repo root, so '.' is tried first.
sub wallpaper_asset_root {
	my @roots = ('.', eval { &subs::install_dir() });
	my %seen;
	foreach my $root (@roots) {
		next unless defined $root && length $root;
		next if $seen{$root}++;
		return $root if -e "$root/public/images/screensavers/landscapes/manifest.json";
	}
	return '.';
}

# Every still the wallpaper picker offers, each with the URL the browser opens.
# A manifest entry whose file name is not a plain component is skipped, so a
# catalog can never name a path outside its directory. The photographs keep
# their own attribution; the generated art is the house's own.
sub wallpaper_landscapes {
	my $root = &wallpaper_asset_root();
	my @sheets = (
		[ 'public/images/screensavers/landscapes/manifest.json', 'landscape' ],
		[ 'public/images/wallpapers/photos/manifest.json',       'photo' ],
		[ 'public/images/wallpapers/manifest.json',              'art' ],
	);
	my @list;
	foreach my $sheet (@sheets) {
		my ($relative, $group) = @{$sheet};
		my $raw = eval { read_file("$root/$relative") } || '';
		my $manifest = eval { decode_json($raw) } || {};
		my $dir = $manifest->{'dir'} // $wallpaper_dir;
		foreach my $image ( @{ ref $manifest->{'images'} eq 'ARRAY' ? $manifest->{'images'} : [] } ) {
			next unless ref $image eq 'HASH';
			my $file = $image->{'file'} // '';
			next unless $file =~ /^[A-Za-z0-9._-]+$/ && $file !~ /\.\./;
			push @list, {
				%{$image}, url => $dir . $file,
				thumb => ($image->{'thumb'} ? $dir . $image->{'thumb'} : $dir . $file),
				group => ($image->{'group'} // $group),
				category => ($image->{'category'} // ($image->{'group'} // $group)),
				tone => ($image->{'tone'} // ''),
			};
		}
	}
	return \@list;
}

# The house's own backgrounds (the marker app's catalog), each with the
# /file_open URL that draws it. Entries without a file or uuid are skipped.
sub wallpaper_house {
	my $raw = eval { &setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || '';
	my $list = eval { decode_json($raw) } || [];
	my @out;
	foreach my $entry ( @{ ref $list eq 'ARRAY' ? $list : [] } ) {
		next unless ref $entry eq 'HASH';
		my $uuid = $entry->{'uuid'} // '';
		my $file = $entry->{'f'} // '';
		next unless $uuid =~ /^[A-Za-z0-9_-]{1,80}$/ && length $file;
		my $url = '/file_open?file=' . url_escape($file)
			. '&app=' . url_escape($entry->{'app'} // '')
			. '&timestamp=' . url_escape($entry->{'server_time'} // '');
		push @out, { %{$entry}, url => $url };
	}
	return \@out;
}

# A stored wallpaper value, or undef when it no longer names a real picture.
# plain, shuffle and theme always stand; a landscape must be in one of the
# manifests and a house uuid still in the catalog, so a deleted file falls back
# to the theme's paint instead of painting nothing.
sub wallpaper_value_clean {
	my $value = shift;
	return undef unless defined $value && length $value;
	$value =~ s/^\s+|\s+$//g;
	return 'plain' if $value eq 'plain';
	return 'shuffle' if $value eq 'shuffle';
	return 'theme' if $value eq 'theme';
	if ($value =~ /^landscape:(.+)$/) {
		my $file = $1;
		return undef unless $file =~ /^[A-Za-z0-9._-]+$/ && $file !~ /\.\./;
		my ($hit) = grep { ($_->{'file'} // '') eq $file } @{ &wallpaper_landscapes() };
		return $hit ? 'landscape:' . $file : undef;
	}
	if ($value =~ /^house:(.+)$/) {
		my $uuid = $1;
		return undef unless $uuid =~ /^[A-Za-z0-9_-]{1,80}$/;
		my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid } @{ &wallpaper_house() };
		return $hit ? 'house:' . $uuid : undef;
	}
	return undef;
}

# How long one shuffled picture stays before the desk changes it, in seconds.
# A device's own value, a whole number from 30 seconds to a week; five minutes
# when nothing is set or the stored value is outside that range.
sub wallpaper_timeout {
	my $device = shift;
	my $value = &misc_setting('wallpaper_timeout', $device);
	return 300 unless defined $value && $value =~ /^\d+$/ && $value >= 30 && $value <= 604800;
	return $value + 0;
}

# The pool index a shuffle should draw for one device in the current timeout
# window. A clock bucket plus a stable hash means a picture stays put for the
# whole timeout across every poll and every process, then changes; no row has to
# remember it, and two devices do not share a picture by luck.
sub wallpaper_shuffle_index {
	my ($seed_text, $count, $timeout) = @_;
	return 0 unless $count && $count > 0;
	$timeout = 300 unless defined $timeout && $timeout =~ /^\d+$/ && $timeout >= 1;
	my $bucket = int( (&rightNow() // 0) / ($timeout * 1000) );
	my $hash = 2166136261;
	foreach my $byte ( unpack('C*', ($seed_text // '') . '|' . $bucket) ) {
		$hash ^= $byte;
		$hash = ($hash * 16777619) & 0xFFFFFFFF;
	}
	return $hash % $count;
}

# The shuffle pool for one theme tone. A picture labelled the opposite of the
# theme is left out, so a dark desk never shuffles in a daylight landscape (and
# a light one never a night sky). A picture that names no tone - a house upload
# made before a tone was measured, or a catalogue written before tones existed -
# cannot be proven either way, so it stays eligible; only a labelled picture is
# refused.
sub wallpaper_tone_pool {
	my ($pool, $tone) = @_;
	return [] unless ref $pool eq 'ARRAY';
	$tone = ($tone // '') eq 'dark' ? 'dark' : 'light';
	return [ grep {
		my $entry_tone = ref $_ eq 'HASH' ? ($_->{'tone'} // '') : '';
		$entry_tone eq '' || $entry_tone eq $tone;
	} @{$pool} ];
}

# The light or dark tone of a picture file, measured when a house picture joins
# the background catalogue. The desk only needs the average brightness, so the
# picture is scaled to one pixel and compared with the same 0.5 luminance line
# theme_state uses. ImageMagick reads the many formats the gallery accepts
# (SVG included) and is tried first; ffmpeg answers when it is absent. A file
# neither tool can read returns '', so the entry stays unmeasured rather than
# guessed, and an unlabelled picture stays eligible for either theme.
sub wallpaper_image_tone {
	my ($path) = @_;
	return '' unless defined $path && length $path && -r $path;
	my $quoted = &shell_quote($path);
	my $probe = sub {
		my ($command) = @_;
		my $out = '';
		eval {
			local $SIG{ALRM} = sub { die "tone probe timed out\n" };
			alarm 8;
			$out = `$command`;
			alarm 0;
		};
		alarm 0;
		return $out;
	};
	foreach my $magick (qw(magick convert)) {
		my $mean = $probe->($magick . ' ' . $quoted . ' -alpha off -colorspace gray -resize 1x1! -format "%[fx:mean]" info: 2>/dev/null');
		$mean =~ s/\s+//g;
		return $mean < 0.5 ? 'dark' : 'light'
			if $mean =~ /^(?:0(?:\.\d+)?|1(?:\.0+)?)$/;
	}
	my $rgb = $probe->('ffmpeg -nostdin -v error -i ' . $quoted . ' -vf scale=1:1 -frames:v 1 -f rawvideo -pix_fmt rgb24 - 2>/dev/null');
	return '' unless length $rgb >= 3;
	my ($r, $g, $b) = unpack('C3', $rgb);
	my $lum = (0.2126 * $r + 0.7152 * $g + 0.0722 * $b) / 255;
	return $lum < 0.5 ? 'dark' : 'light';
}

# Measure the house pictures whose catalogue row still names no tone. This is
# the one-time backfill for pictures catalogued before tones were measured: a
# sealed picture is opened with the house's own key (and the security passwords
# file_decrypter tries), measured in a short-lived temp file, and the row is
# written back with its tone. The work is capped per call so an old shelf is
# filled over a few visits instead of making one page wait; a picture that will
# not open, or that neither probe tool can read, is left for a later pass.
sub wallpaper_house_tones_backfill {
	my ($limit, $secrets, $standards) = @_;
	$limit = 3 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	my $raw = eval { &setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || '';
	my $list = eval { decode_json($raw) } || [];
	return 0 unless ref $list eq 'ARRAY' && scalar @{$list};
	my @missing = grep { ref $_ eq 'HASH' && !length($_->{'tone'} // '') } @{$list};
	return 0 unless @missing;

	my @secrets;
	if (ref $secrets ne 'ARRAY') {
		@secrets = ();
		my $suds = eval { &suds_grabber() } || '';
		push @secrets, $suds if length $suds;
		my $passwords = eval { &db_query('select * from security where level != ? and level != ? order by server_time DESC', 'padlock', 'door')->hashes } || [];
		foreach my $p ( @{$passwords} ) {
			my $secret = &decrypter($suds, $p->{'credential'});
			push @secrets, $secret if defined $secret && length $secret;
		}
	}
	else {
		@secrets = @{$secrets};
	}
	$standards = [ &note_encryption_standards() ] unless ref $standards eq 'ARRAY';

	my %filled;
	foreach my $entry (@missing) {
		last if scalar(keys %filled) >= $limit;
		my $file = $entry->{'f'} // '';
		next unless length $file && -r $file;
		my $tone = '';
		if ($file =~ /\.enc$/i) {
			next unless scalar @secrets;
			my @try = @{$standards};
			if (($entry->{'app'} // '') ne '' && ($entry->{'app_uuid'} // '') =~ /^[A-Za-z0-9_-]{1,80}$/) {
				my $row = eval { &db_select('appointments', undef, { uuid => $entry->{'app_uuid'}, app => $entry->{'app'} })->hashes->[0] };
				my $own = $row ? ($row->{'encryption_standard'} // '') : '';
				unshift @try, $own if length $own && !grep { $_ eq $own } @try;
			}
			my $opened = &sealed_file_open($file, \@secrets, \@try, 0, sub { return &plaintext_verdict($_[0]); });
			next unless $opened && defined $opened->{'data'} && length $opened->{'data'};
			my ($fh, $tmp) = tempfile(SUFFIX => '.picture', UNLINK => 0);
			next unless $fh;
			binmode $fh;
			my $wrote = print $fh $opened->{'data'};
			$wrote = 0 unless close $fh;
			if ($wrote) {
				$tone = &wallpaper_image_tone($tmp);
			}
			unlink $tmp;
		}
		else {
			$tone = &wallpaper_image_tone($file);
		}
		next unless length $tone;
		$filled{ $entry->{'uuid'} // $entry->{'f'} // '' } = 1;
		$entry->{'tone'} = $tone;
	}
	return 0 unless scalar keys %filled;

	# Merge into the catalogue as it stands now, not the copy this call read, so
	# a tone measured here never writes an older picture, or a concurrent
	# removal, back over a newer row.
	my $fresh_raw = eval { &setting_grabber({ app => 'marker', setting => 'backgrounds' }) } || '';
	my $fresh = eval { decode_json($fresh_raw) } || [];
	if (ref $fresh eq 'ARRAY') {
		my %tone_for;
		foreach my $entry (@missing) {
			my $key = $entry->{'uuid'} // $entry->{'f'} // '';
			$tone_for{$key} = $entry->{'tone'} if length($entry->{'tone'} // '');
		}
		my $changed = 0;
		foreach my $entry (@{$fresh}) {
			next unless ref $entry eq 'HASH' && !length($entry->{'tone'} // '');
			my $key = $entry->{'uuid'} // $entry->{'f'} // '';
			next unless length $tone_for{$key};
			$entry->{'tone'} = $tone_for{$key};
			$changed = 1;
		}
		if ($changed) {
			&setting_setter({ app => 'marker', setting => 'backgrounds', value => encode_json($fresh) });
		}
	}
	return scalar keys %filled;
}

# The wallpaper the desk should paint, resolved for one device. The shape is
# what backgroundprinter.js reads: kind is plain, landscape or house; a
# landscape carries its URL, a house pick carries the catalog entry. With no
# explicit pick (or the theme value) the active theme's own wallpaper is used,
# so switching to a dark theme lands on the dark picture that theme names. A
# shuffled picture is stable for wallpaper_timeout seconds, then changes, and
# is drawn from the theme's own tone (a dark theme shuffles dark pictures, a
# light theme light ones).
sub wallpaper_pick {
	my $device = shift;
	my $value = &misc_setting('wallpaper', $device);
	my $opacity = &misc_setting('wallpaper_opacity', $device);
	$opacity = 1 unless defined $opacity && $opacity =~ /^(?:0(?:\.\d+)?|1(?:\.0+)?)$/;
	my $clean = &wallpaper_value_clean($value);

	# No explicit pick, or Follow theme: the active theme's own wallpaper. A
	# theme with none falls back to its paint, so a desk with no picture stays
	# plain rather than drawing an unexpected room.
	my $following_theme = (!defined $clean || $clean eq 'theme') ? 1 : 0;
	if ($following_theme) {
		my $bundle = &active_theme_bundle();
		my $theme_value = ref $bundle eq 'HASH' ? ($bundle->{'wallpaper'} // '') : '';
		my $theme_clean = &wallpaper_value_clean($theme_value);
		$clean = (defined $theme_clean && $theme_clean ne 'theme') ? $theme_clean : 'plain';
	}

	if ($clean eq 'plain') {
		return { value => ($following_theme ? 'theme' : 'plain'), kind => 'plain', opacity => $opacity + 0 };
	}
	if ($clean =~ /^landscape:(.+)$/) {
		my $file = $1;
		my ($landscape) = grep { ($_->{'file'} // '') eq $file } @{ &wallpaper_landscapes() };
		return { value => $clean, kind => 'landscape', url => $landscape->{'url'},
			title => $landscape->{'title'} // '', file => $file,
			tone => $landscape->{'tone'} // '', opacity => $opacity + 0 } if $landscape;
	}
	if ($clean =~ /^house:(.+)$/) {
		my $uuid = $1;
		my ($house) = grep { ($_->{'uuid'} // '') eq $uuid } @{ &wallpaper_house() };
		return { value => $clean, kind => 'house', house => $house, tone => ($house->{'tone'} // ''), opacity => $opacity + 0 } if $house;
	}
	if ($clean eq 'shuffle') {
		my @pool = @{ &wallpaper_tone_pool(
			[ @{ &wallpaper_house() }, @{ &wallpaper_landscapes() } ],
			&theme_is_dark() ? 'dark' : 'light',
		) };
		if (scalar @pool) {
			my $timeout = &wallpaper_timeout($device);
			# Seed with the machine, not just the clock: two desks that shuffle on the
			# same schedule should not draw the same picture by accident.
			my $seed = (defined $device && length $device) ? $device : &signatorial_designer();
			my $picked = $pool[ &wallpaper_shuffle_index($seed, scalar @pool, $timeout) ];
			if (defined $picked->{'uuid'}) {
				return { value => 'shuffle', kind => 'house', shuffle => 1, timeout => $timeout,
					house => $picked, tone => ($picked->{'tone'} // ''), opacity => $opacity + 0 };
			}
			return { value => 'shuffle', kind => 'landscape', shuffle => 1, timeout => $timeout,
				url => $picked->{'url'}, title => $picked->{'title'} // '', file => $picked->{'file'},
				tone => $picked->{'tone'} // '', opacity => $opacity + 0 };
		}
		return { value => 'shuffle', kind => 'plain', shuffle => 1, opacity => $opacity + 0 };
	}
	return { value => 'plain', kind => 'plain', opacity => $opacity + 0 };
}

# The picture currently on the desk as a wallpaper a theme may store. Resolves
# the active Display choice (including the theme's own picture and shuffle's
# current pick) to landscape:..., house:... or plain, so saving a theme can
# take the background the person already has loaded.
sub wallpaper_current_for_theme {
	my $device = shift;
	my $pick = eval { &wallpaper_pick($device) } || {};
	return '' unless ref $pick eq 'HASH';
	my $value = $pick->{'value'} // '';
	return &theme_safe_wallpaper($value) if $value =~ /^(?:landscape|house):/;
	if (($pick->{'kind'} // '') eq 'landscape' && length($pick->{'file'} // '')) {
		return &theme_safe_wallpaper('landscape:' . $pick->{'file'});
	}
	if (($pick->{'kind'} // '') eq 'house' && ref $pick->{'house'} eq 'HASH') {
		my $uuid = $pick->{'house'}->{'uuid'} // '';
		return &theme_safe_wallpaper('house:' . $uuid) if length $uuid;
	}
	return 'plain' if ($pick->{'kind'} // '') eq 'plain';
	return '';
}

# A misc setting that names a folder on this machine. The configure panel's Me
# tab writes the signatorial row, but the class row is shared by machines that
# are not alike - a laptop and a tablet are both 'computer' - and a recording,
# upload or studio take read from the class used to land in another machine's
# /sdcard path. Read this machine first, then the class it inherited.
sub misc_machine_setting {
	my $setting = shift;
	return undef unless defined $setting && length $setting;
	my $class = &device_setter();
	my $machine = &signatorial_designer();
	my $value;
	if (defined $machine && length $machine && $machine ne $class) {
		$value = &setting_grabber({ app => 'misc', setting => $setting, device => $machine });
	}
	$value = &setting_grabber({ app => 'misc', setting => $setting, device => $class })
		unless defined $value && length $value;
	# This machine's own folder, or the local default when the value it found is
	# an Android path on a desktop or a folder whose parent cannot be made. The
	# class row is shared with machines that are not alike, so an unsuitable
	# inherited path is never adopted.
	return &subs::folder_location($setting, $value);
}

# The desk's material as the layout and universal.css name it. 'plain' was the
# solid rounded pill's old internal value; it reads as 'round' now that Plain
# means the clothesline as it looked before the materials (internal 'classic').
sub texture_name {
	my $value = shift;
	unless (defined $value) {
		# A theme carries its own material. An explicit override chosen from the
		# Misc panel while the theme is active wins over it; the Misc Texture is
		# what a desk with no theme in charge wears.
		my $bundle = &active_theme_bundle();
		if ($bundle->{'slug'}) {
			my $override = &theme_override('texture_override', $bundle->{'slug'});
			if (defined $override && length $override && grep { $_ eq $override } @gb::textures) {
				$value = $override;
			}
			elsif (defined $bundle->{'texture'} && length $bundle->{'texture'}) {
				$value = $bundle->{'texture'};
			}
		}
		$value = &misc_setting('texture') unless defined $value && length $value;
	}
	$value = 'round' if defined $value && $value eq 'plain';
	# a stored material the roster no longer carries (sandglass was retired)
	# falls back to the house default, on the server as on the canvas, rather
	# than naming a material no stylesheet dresses any more
	$value = 'soft' unless defined $value && length $value && grep { $_ eq $value } @gb::textures;
	return $value;
}

# The desk's corner radius, in pixels. A theme carries its own corner; an
# explicit choice made from Misc while that theme is active (corner_override)
# wins over it, and with no theme in charge the Misc slider (corner_radius) is
# the value. It is held between 0 (square) and the 28px the theme editor allows,
# so no surface is rounded past its own middle. The layout seeds it as
# --corner_radius, which --jawnos-corner falls back to; every window, control
# and panel rounds by that property.
sub corner_radius {
	my $value;
	my $bundle = &active_theme_bundle();
	if ($bundle->{'slug'}) {
		my $override = &theme_override('corner_override', $bundle->{'slug'});
		if (defined $override && $override =~ /^\s*(\d{1,2})\s*(?:px)?\s*$/) {
			$value = $1 + 0;
		}
		elsif (defined $bundle->{'corner'} && $bundle->{'corner'} =~ /^\s*(\d{1,2})\s*(?:px)?\s*$/) {
			$value = $1 + 0;
		}
	}
	unless (defined $value) {
		my $misc = &misc_setting('corner_radius');
		if (defined $misc && $misc =~ /^\s*(\d{1,2})\s*(?:px)?\s*$/) {
			$value = $1 + 0;
		}
	}
	$value = 12 unless defined $value;
	$value = 0 if $value < 0;
	$value = 28 if $value > 28;
	return $value;
}

sub settings_grabber {
	my $settings = shift;
#	return {};

	if ($settings->{'uuid'}) {
		my $s = &subs::db_select_simple('settings', undef, { value => $settings->{'uuid'}, setting => 'uuid', subsetting => $settings->{'subsetting'} })->hashes->[0];
		$settings->{'app'} = $s->{'app'};
	}


	my $app = defined $settings->{'app'} ? &subs::text_chars($settings->{'app'}) : undef;
	my $device_defined = 0;
	$device_defined = 1 if $settings->{'device'};
	my $machine = (!$device_defined && &setting_app_is_machine($app));
	$settings->{'device'} = $settings->{'device'} || ($machine ? &setting_machine_device() : &device_setter());
#	$settings->{'device'} = $device unless $settings->{'device'} ne '';
	my $returner = { app => $app };

	my $fetch = sub {
		my ($device) = @_;
		my $query = 'select * from settings where app=? and device=?';
		my @args = ($app, $device);
		if ($settings->{'settings'}) {
			my @wanted = @{$settings->{'settings'}};
			return [] unless scalar @wanted;
			$query .= ' and ( ' . join(' or ', ('setting = ?') x scalar @wanted) . ' )';
			push @args, @wanted;
		}
		my $rows = &db_raw($query, @args) || [];
		if ($settings->{'subsetting'}) {
			@{$rows} = grep { (($_->{'subsetting'} // '') eq $settings->{'subsetting'}) } @{$rows};
		}
		return $rows;
	};
	my $list = $fetch->($settings->{'device'});
	# The machine's own row is the answer; the device-class row is what the
	# machine had before this rule and what an app born earlier still holds, so
	# it fills only the keys the machine has not written yet. A key the machine
	# does hold is never taken from the class - a peer's synced value must not
	# win here just because it is newer.
	if ($machine) {
		my $class = &device_setter();
		if (($settings->{'device'} // '') ne ($class // '')) {
			my %have = map { ($_->{'setting'} // '') => 1 } @{$list};
			foreach my $row ( @{ $fetch->($class) } ) {
				next if $have{$row->{'setting'} // ''}++;
				push @{$list}, $row;
			}
		}
	}
	foreach my $s ( @{$list } ) {
		next unless defined $s->{'setting'};
		$returner->{$s->{'setting'}} = $s->{'value'};
	}
	# The custom OpenAI-compatible endpoint list and each custom key are house
	# rows: read them from `all` so a list saved on one machine reaches every
	# other, while a legacy per-device row still answers until the next save.
	if (!$device_defined && ($app // '') eq 'mail') {
		my $wanted = $settings->{'settings'};
		my $house = eval { &db_raw('select * from settings where app=? and device=?', $app, &warranty_device()) } || [];
		foreach my $row ( @{$house} ) {
			my $name = $row->{'setting'} // '';
			next unless &ai_house_setting($app, $name);
			next if $wanted && !grep { $_ eq $name } @{$wanted};
			next if $settings->{'subsetting'} && (($row->{'subsetting'} // '') ne $settings->{'subsetting'});
			$returner->{$name} = $row->{'value'};
		}
	}
	# The Studio's saved pedalboard and mastering-rack libraries are one library
	# each for the house, stored on the house row (device 'all'). However this
	# machine's class row was read above, the house row wins for these keys, so
	# settings_grabber({app=>'studio'}) shows the same boards and racks on every
	# machine.
	if (!$device_defined && ($app // '') eq 'studio'
		&& (!$settings->{'settings'} || grep { $_ eq 'pedalboards' } @{$settings->{'settings'}})) {
		my $house = eval { &db_raw('select value from settings where app=? and device=? and setting=?', 'studio', &warranty_device(), 'pedalboards') };
		$returner->{'pedalboards'} = $house->[-1]->{'value'} if $house && scalar @{$house};
	}
	if (!$device_defined && ($app // '') eq 'studio'
		&& (!$settings->{'settings'} || grep { $_ eq 'master_racks' } @{$settings->{'settings'}})) {
		my $house = eval { &db_raw('select value from settings where app=? and device=? and setting=?', 'studio', &warranty_device(), 'master_racks') };
		$returner->{'master_racks'} = $house->[-1]->{'value'} if $house && scalar @{$house};
	}
	# A warranty is one value for the house (warranty_device): the house row wins
	# over this device's legacy one, so the Configure panel shows what every
	# machine will use.
	if (!$device_defined && (!$settings->{'settings'} || grep { $_ eq 'warranty' } @{$settings->{'settings'}})) {
		my $house = eval { &db_raw('select value from settings where app=? and device=? and setting=?', $app, &warranty_device(), 'warranty') };
		$returner->{'warranty'} = $house->[-1]->{'value'} if $house && scalar @{$house};
	}
	# (the old fallback here re-called $q->hashes, which is exhausted by then and
	# always empty - dead code; the loop above already set every fetched setting)
	unless ($returner->{'uuid'}) {
		if (($settings->{'benign'} || 0) != 1) {
			my $uuid = &random_string_creator(25);
			$returner->{'uuid'} = $uuid;
			&setting_setter({ app => $app, setting => 'uuid', subsetting => $settings->{'subsetting'}, value => $uuid });
		}
	}
	if (exists $returner->{'colour'} && !$settings->{'benign'}) {
		# a blank colour gets one; an existing colour is left alone so a theme
		# change does not repaint the appointments behind the user's back
		$returner->{'colour'} = &theme_colour_for_app($app, $returner->{'colour'}, $settings->{'device'}) unless (length $returner->{'colour'});
	}
	if (!$settings->{'benign'} && length($returner->{'colour'} || '')) {
		# colour is the light face and dark_colour the dark one. An app born on a
		# dark desktop stored that cut as its colour, so restore the pair here: a
		# light desk then paints the light step instead of a near-black plate.
		($returner->{'colour'}, $returner->{'dark_colour'}) = &appointment_colours($returner->{'colour'}, $returner->{'dark_colour'});
	}
	return $returner;
}

# Pinned window places in one read, for the press-time preview. A window with
# place=lock keeps the box saved in dimensions; windowPlaceRestore rescales it
# from the screen it was saved on (vw/vh). This reads the same row preference
# the window does: this machine's own row for a machine app, then its device
# class, then the person's own (Me/signatorial), then a house-wide ('all') row,
# then the newest row any device holds. The map is
# app -> { left, top, width, height, vw, vh }.
sub app_window_places {
	my $dev = &device_setter();
	my $sig = &signatorial_designer();
	my $machine = &setting_machine_device();
	# settings_grabber asks a machine app's own row first, then fills the keys
	# it has not written from the device class. The preview has to rank the
	# same way, or a Music place on one and its box on the other reads as two
	# unrelated rows and the press predicts a cascade while the window opens
	# at its anchor.
	my %rank_cache;
	my $rank_for = sub {
		my ($app) = @_;
		return $rank_cache{$app} if $rank_cache{$app};
		my %rank = ( 'all' => 2 );
		if (&setting_app_is_machine($app)) {
			$rank{$machine} = 4 if defined $machine && length $machine;
			$rank{$dev} = 3 if defined $dev && length $dev && $dev ne $machine;
		}
		else {
			$rank{$dev} = 4 if defined $dev && length $dev;
			$rank{$sig} = 3 if defined $sig && length $sig && $sig ne $dev;
		}
		$rank_cache{$app} = \%rank;
		return \%rank;
	};
	my %pick;
	my $rows = eval {
		&db_query("select app, device, setting, value, server_time from settings where setting in (?, ?) and value is not null and value != ''", 'place', 'dimensions')->hashes
	} || [];
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'};
		my $setting = $row->{'setting'};
		my $value = $row->{'value'};
		next unless defined $app && length $app && defined $value && length $value;
		next unless $setting eq 'place' || $setting eq 'dimensions';
		my $key = $app . "\0" . $setting;
		my $r = $rank_for->($app)->{ $row->{'device'} // '' } || 1;
		my $time = 0 + ($row->{'server_time'} // 0);
		my $seen = $pick{$key};
		if (!$seen || $r > $seen->{'rank'} || ($r == $seen->{'rank'} && $time >= $seen->{'time'})) {
			$pick{$key} = { rank => $r, time => $time, value => $value, device => ($row->{'device'} // '') };
		}
	}
	my %map;
	foreach my $key ( keys %pick ) {
		my ($app, $setting) = split /\0/, $key, 2;
		next unless $setting eq 'place';
		my $place = $pick{ $app . "\0" . 'place' };
		next unless $place && ($place->{'value'} // '') eq 'lock';
		my $dims = $pick{ $app . "\0" . 'dimensions' };
		next unless $dims && defined $dims->{'value'} && length $dims->{'value'};
		# A place and a box are one window's saved place when they name the
		# same device, or - for a machine app - when they are the machine's
		# row and the device-class row settings_grabber fills it with.
		my $place_dev = $place->{'device'} // '';
		my $dims_dev = $dims->{'device'} // '';
		my $paired = ($place_dev eq $dims_dev);
		if (!$paired && &setting_app_is_machine($app)) {
			my %pair;
			$pair{$machine} = 1 if defined $machine && length $machine;
			$pair{$dev} = 1 if defined $dev && length $dev;
			$paired = 1 if $pair{$place_dev} && $pair{$dims_dev};
		}
		next unless $paired;
		my $d = eval { &decode_json($dims->{'value'}) } || {};
		next unless ref $d eq 'HASH';
		my %box = ( left => 0, top => 0, width => 0, height => 0, vw => 0, vh => 0 );
		foreach my $k ( qw(left top width height vw vh) ) {
			next unless defined $d->{$k} && $d->{$k} =~ /^-?\d+(?:\.\d+)?$/;
			$box{$k} = 0 + $d->{$k};
		}
		next unless $box{'width'} > 0 && $box{'height'} > 0 && $box{'vw'} > 0 && $box{'vh'} > 0;
		$map{$app} = \%box;
	}
	return \%map;
}

sub setting_deleter {
	%setting_memo = ();
	my $setting = shift;
	# the same decode the write gate applies, so a byte-string caller deletes
	# the row its character string names instead of leaving it behind
	$setting->{'app'} = defined $setting->{'app'} ? &subs::text_chars($setting->{'app'}) : undef;
	$setting->{'setting'} = &subs::text_chars($setting->{'setting'}) if defined $setting->{'setting'};
	$setting->{'subsetting'} = &subs::text_chars($setting->{'subsetting'}) if defined $setting->{'subsetting'};
	$setting->{'device'} = $setting->{'device'} || &device_setter();
	$setting->{'device'} = &subs::text_chars($setting->{'device'}) if defined $setting->{'device'};
	# A settings row has no uuid, so a peer that still holds it can hand it back
	# on the next pull. Name the key in a tombstone. The moment is the delete,
	# not the row's own timestamp: a later write is a deliberate re-add and must
	# be allowed to land. Only a row that was really here gets a tombstone, or
	# applying a peer's tombstone would write a fresh one on every pass.
	my $server_time = $setting->{'server_time'} || &subs::rightNow();
	my $named = defined $setting->{'app'} && defined $setting->{'setting'};
	if ($setting->{'subsetting'}) {
		my %key = (app => $setting->{'app'}, setting => $setting->{'setting'}, subsetting => $setting->{'subsetting'}, device => $setting->{'device'});
		my $existed = eval { scalar @{ &db_select('settings', ['uuid'], \%key)->hashes || [] } } || 0;
		&db_delete('settings', \%key);
		&subs::deletion_registration({ table => 'settings', %key, server_time => $server_time }) if $named && $existed;
	}
	else {
		my %key = (app => $setting->{'app'}, setting => $setting->{'setting'}, device => $setting->{'device'});
		my $existed = eval { scalar @{ &db_select('settings', ['uuid'], \%key)->hashes || [] } } || 0;
		&db_delete('settings', \%key);
		&subs::deletion_registration({ table => 'settings', %key, server_time => $server_time }) if $named && $existed;
	}
	return $setting;
}

# The house's mark is stored as a whole data: URI in settings (the upload writes
# the URI, not a file). Pages used to inline that value into a <link rel=icon>,
# so every manager document carried the image before any markup - 195 KB of a
# 265 KB page, and base64 of a PNG compresses poorly. The favicon route is now
# the one reader; a page only names its URL.
sub logo_data_uri {
	my $q = eval { &db_query("select value from settings where app = 'me' and setting = 'logo' and value is not null and value != '' order by server_time desc limit 1") };
	return undef unless $q;
	my $row = $q->hashes->[0];
	return (ref $row eq 'HASH' && defined $row->{'value'} && length $row->{'value'}) ? $row->{'value'} : undef;
}

# A data: URI split into its media type and bytes. The stored logo is written
# with the prefix, so the route answers with both the content type and the file.
sub data_uri_parts {
	my ($uri) = @_;
	return undef unless defined $uri && $uri =~ /^data:([A-Za-z0-9.+\/-]+);base64,(.*)$/s;
	my ($mime, $b64) = ($1, $2);
	$b64 =~ s/\s+//g;
	my $bytes = eval { decode_base64($b64) };
	return undef unless defined $bytes && length $bytes;
	return { mime => $mime, bytes => $bytes };
}

# Apps whose stored name is a repetition or a mojibake cascade are not names a
# person can use: the keys reach hundreds of kilobytes and every settings index
# carries them. Hiding one under a short __orphan_ key keeps the rows (and the
# app's uuid/values) and is an ordinary update the sync rail carries, unlike a
# delete which a peer could hand back. The start menu already hides every app
# whose key starts with two underscores, so no page has to learn a new rule.
sub settings_orphan_plan {
	my ($apps) = @_;
	my @apps = grep { defined } @{ $apps || [] };
	my %taken = map { $_ => 1 } @apps;
	my @rename;
	for my $app (@apps) {
		next if $app =~ /^__orphan_/;
		my $corrupt = &name_overlong($app);
		unless ($corrupt) {
			# A byte string's mojibake shows as C3 83/C3 82/C3 A2 (the second
			# encoding of the mark); a character string shows as the visible
			# letters. A clean typographic apostrophe is E2 80 99 and is not
			# caught by either test.
			$corrupt = utf8::is_utf8($app)
				? ($app =~ /[\x{00C3}\x{00C2}\x{00E2}]/ ? 1 : 0)
				: ($app =~ /\xC3[\x83\x82\xA2]/ ? 1 : 0);
		}
		next unless $corrupt;
		my $base = '__orphan_' . substr(sha256_hex($app), 0, 12);
		my $new = $base;
		my $n = 2;
		$new = $base . '_' . $n++ while $taken{$new};
		$taken{$new} = 1;
		push @rename, { from => $app, to => $new, length => length($app) };
	}
	return { rename => \@rename, count => scalar @rename };
}

# A relational membership array (sc_<construct>) names other apps by their uuid
# rows. It is a set, not a log: the relational window resolves each uuid back to
# an app, so a uuid that names nothing - or the app's own uuid - draws nothing.
# Two write paths used to push without a guard, and a list that already held a
# uuid grew by one copy on every construct change; one coffee row carried 8,192
# copies of its own uuid. Keep the first appearance of each drawable uuid.
#
# $known is a uuid => app map from the caller's own view of the house. It is
# optional: the runtime write paths pass none (an unknown uuid may be a peer's
# app not yet seen here), while the migration passes it to drop dangling names.
sub sc_list_clean {
	my ($list, $self_uuid, $known) = @_;
	$list = [] unless ref $list eq 'ARRAY';
	my (@out, %seen);
	foreach my $uuid ( @{$list} ) {
		next unless defined $uuid && length $uuid;
		next if $uuid eq 'all';
		next if defined $self_uuid && length $self_uuid && $uuid eq $self_uuid;
		next if $seen{$uuid}++;
		next if $known && !$known->{$uuid};
		push @out, $uuid;
	}
	return \@out;
}

# The machine's own hostname, from the platform seam: one memoised read of the
# kernel nodename, no process per page. Kept as a domain name because the manager
# and every app already ask for it here.
sub machine_hostname {
	require JawnOS::Platform::Net;
	return JawnOS::Platform::Net::hostname();
}

1;
