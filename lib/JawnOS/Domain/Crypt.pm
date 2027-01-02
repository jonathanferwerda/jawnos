#!/usr/bin/perl
package subs;

# Crypt: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Crypt::Simple;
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
use Scalar::Util qw(reftype);
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our %H;
our $config;
our $database;
our $device;
our $gb;
our %m;
# Note.pm's three-second security snapshot; rotation_sweep drops it so the
# 'oldkey' row it just wrote is in the candidate list.
our $note_security_memo;

# --- rotation -----------------------------------------------------------------
# Replace the house key with a fresh random one. Everything the database seals is
# re-sealed in place: the vault, the level-1 canary, the security history (earlier
# oldkey wraps included), note-shaped and binary-shaped settings values, and the
# neighbour-link credentials. The old key is wrapped under the new one as an
# 'oldkey' security row, which the file and note paths consult when deriving
# candidate secrets - so content sealed before the rotation still opens. The
# recovery code sealed the old key and is set aside (recovery_stale). Sessions do
# not survive: every suds_id changes, so browsers re-admit themselves through
# their device keys. $target lets a caller supply the key instead of generating
# one: probes rotate back with it, and /manager/key_push adopts a peer's new
# key with it; the local rotation route never passes it.
# One stored value, re-sealed from one house key to another. Returns undef when
# the value is sealed with neither the current key nor the legacy empty
# passphrase; the new sealed value otherwise. The unwrap is exact - Crypt::Simple
# checks its own digest and refuses a key that did not seal the value - so a
# value's bytes are proven, not guessed (its output is base64, so a shape test
# would say nothing). A note carries ':::---:::' inside that outer layer, and its
# own openssl layer is keyed to the real secret: it is remade whole, since
# re-wrapping only the outer layer would not open later. Values from the era when
# encrypter sealed under the empty passphrase are upgraded too - that key is
# public knowledge, so leaving them is leaving them readable to anyone holding a
# copy of the database.
# Unwrap a stored value's outer layer under exactly one secret. A value this
# build seals starts with JS1 (AES-GCM); a value from an older build is
# Crypt::Simple. decrypter_strict opens either under $secret and refuses the
# empty-key fallback, so a caller can still tell "sealed under this key" from
# "sealed under the public empty key" with a second call. This used to import
# Crypt::Simple only, which returned undef for every JS1 blob - so the rotation
# sweep, key_push_envelope and the /manager/key_push receiver could not unwrap
# anything this build had sealed.
sub crypt_simple_unwrap {
	my ($secret, $v) = @_;
	return undef unless defined $v && length $v;
	return &decrypter_strict($secret, $v);
}

sub rotation_reseal_value {
	my ($v, $K, $Knew) = @_;
	return unless defined $v && length $v && $K && $Knew;
	my $inner = &crypt_simple_unwrap($K, $v);
	$inner = &crypt_simple_unwrap('', $v) unless defined $inner;
	return unless defined $inner;
	return &reseal_unwrapped_value($inner, $v, $K, $Knew);
}

# The half both re-seal sweeps share: the outer layer is already unwrapped, so
# this decides note or plain blob and hands back the value sealed under $Knew.
# A note carries ':::---:::' inside that outer layer, and its own openssl layer
# is keyed to the real secret ($K reaches a legacy note's inner layer through
# note_decrypter's own fallback), so it is remade whole - re-wrapping only the
# outer layer would not open later.
sub reseal_unwrapped_value {
	my ($inner, $v, $K, $Knew) = @_;
	if (index($inner, ':::---:::') >= 0) {
		my $plain = &note_decrypter($K, $v);
		return unless defined $plain && length $plain;
		my $re = &note_encrypter($Knew, $plain);
		return unless $re && &note_decrypter($Knew, $re) eq $plain;
		return $re;
	}
	my $re = &encrypter($Knew, $inner);
	return unless $re && &decrypter($Knew, $re) eq $inner;
	return $re;
}

# The standalone form of the rotation's legacy side effect: re-seal one value
# still locked by the empty-passphrase era and leave everything else exactly
# alone (a value already under $K reports back as undefined, so nothing is ever
# rewritten for nothing).
sub legacy_reseal_value {
	my ($v, $K) = @_;
	return unless defined $v && length $v && $K;
	return if defined &crypt_simple_unwrap($K, $v);
	my $inner = &crypt_simple_unwrap('', $v);
	return unless defined $inner;
	return &reseal_unwrapped_value($inner, $v, $K, $K);
}

sub rotate_house_key {
	my ($target) = @_;
	my $K = &suds_grabber();
	return { ok => 0, error => 'no key on this machine' } unless $K;
	my $Knew = $target || &code_chars_make(40);
	return { ok => 0, error => 'the new key is the old key' } if $Knew eq $K;
	my $canary = &encrypter($Knew, $Knew);
	my $wrapped = &encrypter($Knew, $K);
	my $sealed = &note_encrypter(&house_key(), $Knew);
	return { ok => 0, error => 'the new key would not seal' } unless $canary && $wrapped && $sealed;
	my ($db,$database) = &database_grabber();
	return { ok => 0, error => 'no database' } unless $db;
	my $now = &rightNow();
	# A controller runs no Minion worker, so the jobs this rotation queues would
	# never run there. Its resident rotation reseal loop reads the marker below:
	# the marker carries the push, and it stays until that loop has walked the
	# files too. On every other device the queue takes the files and the push, and
	# the tagged file job clears the marker when its last slice finishes.
	my $controller = (defined $device && $device eq 'controller') ? 1 : 0;

	# The old key is wrapped under the new one before anything moves, so a kill
	# in the window between the vault flip and the sweep leaves every
	# pre-rotation value reachable from the new key instead of orphaning the
	# ones sealed under the old one.
	&db_insert('security', { level => 'oldkey', credential => $wrapped, database => $database, timestamp => $now, server_time => $now });
	# The key material moves next, and remote_duty with it: every worker
	# re-resolves on its next settings write, so a write during the sweep below
	# seals under the new key instead of landing in the old one.
	&vault_seed($Knew, 1);
	&db_query('update security set credential = ? where level = 1', $canary);
	$gb::suds = $Knew;
	&setting_setter({ app => '__president', setting => 'remote_duty', value => $now });

	# The sweep below re-seals every stored value; a kill in the middle leaves
	# some under the old key. The marker names the rotation's start so a worker
	# starting later can finish the sweep from the queue
	# (rotation_resume_check), and on a controller it also says whether the push
	# is that loop's to do. A prior marker is replaced, never duplicated.
	my $marker = encode_json({ before => $now, push => $controller ? 1 : 0 });
	my $pending = &db_select('settings', ['rowid'], { app => '__president', setting => 'rotation_pending', device => 'all' });
	my $pending_row = $pending ? $pending->hashes->[0] : undef;
	if ($pending_row) {
		&db_update('settings', { value => $marker, timestamp => $now, server_time => $now }, { rowid => $pending_row->{'rowid'} });
	}
	else {
		&db_insert('settings', { app => '__president', setting => 'rotation_pending', device => 'all', value => $marker, timestamp => $now, server_time => $now });
	}
	my $counts = &rotation_sweep($Knew, $now, {});
	# The marker outlives the database sweep on every device: the file walk and
	# the push are still ahead. Name the phase and keep the sweep's totals in the
	# marker and the progress row, so a screen can follow the work and the file
	# job can merge those totals into the last record. The job that finishes the
	# walk clears the marker; this function never does.
	my $counts_hash = {
		settings => $counts->{'settings'} || 0,
		security => $counts->{'security'} || 0,
		links => $counts->{'links'} || 0,
	};
	&rotation_marker_update({ phase => 'files', counts => $counts_hash });
	&rotation_progress_write({ phase => 'files', resealed => 0, files => 0, %{$counts_hash} });

	# the recovery code sealed the old key; it is set aside with the note to
	# write down a new one
	my $recovery = &db_select('settings', ['rowid'], { app => '__president', setting => 'recovery' })->hashes;
	if (scalar @{$recovery}) {
		&db_delete('settings', { app => '__president', setting => 'recovery' });
		&db_delete('settings', { app => '__president', setting => 'recovery_stale' });
		&db_insert('settings', { app => '__president', setting => 'recovery_stale', device => 'all', value => 'key_rotation', timestamp => $now, server_time => $now });
	}
	# every wrapped share opens the old key; a copy of the database must not keep
	# one that still names it. Paper shares are not here to clear.
	&house_key_share_clear();
	return { ok => 1, at => $now, key_id => &suds_id($Knew), old_key_id => &suds_id($K), settings => $counts->{settings}, security => $counts->{security}, links => $counts->{links} };
}

# The re-seal half of a rotation, split out so a rotation cut short can finish
# from the queue. A value may still be sealed under the key just retired (the
# 'oldkey' security row, written before the vault moved) or under the empty
# passphrase of an older build, so every value is tried against each candidate
# note_legacy_candidates can prove; the first that unwraps exactly wins.
# Running it again is safe: a value already under $Knew simply re-seals under
# $Knew.
sub rotation_sweep {
	my ($Knew, $before, $opts) = @_;
	my $counts = { settings => 0, security => 0, links => 0 };
	return $counts unless defined $Knew && length $Knew;
	# note_security_rows memoises a three-second snapshot; drop it so the
	# 'oldkey' row written just before this sweep is in the candidate list.
	$subs::note_security_memo = undef;
	my $candidates = &note_legacy_candidates($Knew);
	$candidates = [] unless ref $candidates eq 'ARRAY';
	push @{$candidates}, $Knew unless grep { defined $_ && $_ eq $Knew } @{$candidates};
	my $reseal = sub {
		my ($v) = @_;
		return unless defined $v && length $v;
		foreach my $cand ( @{$candidates} ) {
			next unless defined $cand && length $cand;
			my $re = &rotation_reseal_value($v, $cand, $Knew);
			return $re if defined $re;
		}
		return;
	};

	# Write one re-sealed value, but only if the row still holds what was read.
	# The sweep can run as a background job while the house is live; an
	# unconditional update would overwrite a value another worker wrote between
	# the read and the write. On a lost race, re-read and re-seal the new bytes
	# (which may already be under the new key - re-sealing them is harmless and
	# idempotent).
	my $write = sub {
		my ($table, $id, $value_col, $value) = @_;
		for my $attempt (1 .. 3) {
			return 0 unless defined $value && length $value;
			my $re = $reseal->($value);
			return 0 unless defined $re;
			my $res = &db_update($table, { $value_col => $re }, { rowid => $id, $value_col => $value });
			return 1 if $res && $res->rows;
			my $fresh = &db_select($table, ['rowid', $value_col], { rowid => $id })->hashes->[0];
			return 0 unless $fresh;
			$value = $fresh->{$value_col};
		}
		return 0;
	};

	# settings: every value that proves its seal is re-sealed (see
	# rotation_reseal_value); a handful of API keys and blobs usually pass, but
	# the sweep must find them all
	my $settings = &db_select('settings', ['rowid','setting','value'], {})->hashes;
	foreach my $row ( @{$settings} ) {
		$counts->{settings}++ if $write->('settings', $row->{'rowid'}, 'value', $row->{'value'});
	}

	# security: apart from the canary and the door, every credential that
	# proves its seal is re-sealed; the history keeps each layer one decrypt
	# away from the live key. Padlock and door hold no key material.
	my $secs = &db_select('security', ['rowid','level','credential'], {})->hashes;
	foreach my $row ( @{$secs} ) {
		next if $row->{'level'} eq 'padlock' || $row->{'level'} eq 'door' || $row->{'level'} eq '1';
		$counts->{security}++ if $write->('security', $row->{'rowid'}, 'credential', $row->{'credential'});
	}

	# neighbour-link credentials (the mesh's stored secrets)
	my $links = &db_select('neighbour_link', ['rowid','credential'], {})->hashes;
	foreach my $row ( @{$links} ) {
		$counts->{links}++ if $write->('neighbour_link', $row->{'rowid'}, 'credential', $row->{'credential'});
	}
	return $counts;
}

# The queue's half of rotation_resume_check: finish the sweep a killed rotation
# left behind, then put the file walk on the queue. The marker outlives both; the
# tagged file job clears it when its last slice finishes. Running this with no
# marker is a harmless second sweep.
sub rotation_sweep_job {
	my ($job, $data) = @_;
	my $Knew = &suds_grabber();
	unless ($Knew) { $job->fail('there is no key on this machine'); return }
	my $before = (ref $data eq 'HASH' && defined $data->{'before'}) ? $data->{'before'} : 0;
	my $keep_marker = (ref $data eq 'HASH' && $data->{'keep_marker'}) ? 1 : 0;
	my $counts = &rotation_sweep($Knew, $before, {});
	if ($keep_marker) {
		# The controller's resident loop drives the file walk and the push, and
		# finalizes after both. It wants only the sweep's result.
		$job->finish($counts);
		return;
	}
	# The queue's one-shot finishes the database half; the files and the push are
	# still ahead. Name the phase, carry the totals into the marker and the
	# progress row, and hand the file walk to the queue. The marker stays until
	# that job's last slice finishes.
	my $counts_hash = {
		settings => $counts->{'settings'} || 0,
		security => $counts->{'security'} || 0,
		links => $counts->{'links'} || 0,
	};
	&rotation_marker_update({ before => $before, phase => 'files', counts => $counts_hash });
	&rotation_progress_write({ phase => 'files', resealed => 0, files => 0, %{$counts_hash} });
	&rotation_files_job_ensure($before);
	$job->finish($counts);
}

# A killed rotation leaves its marker behind. Look at the phase before putting
# work back on the queue: a marker already walking files must not be swept again,
# and a marker already pushing must not start a second sweep.
# The last completed rotation's record, or undef when there is none.
sub rotation_last_read {
	my $rows = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_last', device => 'all' });
	my $row = $rows ? $rows->hashes->[0] : undef;
	return undef unless $row && defined $row->{'value'} && length $row->{'value'};
	my $last = eval { decode_json($row->{'value'}) };
	return ref $last eq 'HASH' ? $last : undef;
}

# A marker older than the last completed rotation is not work. A rotation's
# delete never travels with the sync, so a machine that still holds the row can
# hand it back after the rotation finished - and every resume then walked the
# whole library again. The completed record is the authority.
sub rotation_marker_stale {
	my ($marker, $last) = @_;
	return 0 unless ref $marker eq 'HASH' && ref $last eq 'HASH';
	my $before = $marker->{'before'};
	my $at = $last->{'at'};
	return 0 unless defined $before && length $before && defined $at && length $at;
	return $at > $before ? 1 : 0;
}

sub rotation_resume_check {
	my $marker = &rotation_marker_read();
	return 0 unless $marker;
	# A leftover the sync handed back: the rotation it names has finished.
	if (&rotation_marker_stale($marker, &rotation_last_read())) {
		&db_delete('settings', { app => '__president', setting => 'rotation_pending', device => 'all' });
		return 0;
	}
	my $before = defined $marker->{'before'} ? $marker->{'before'} : 0;
	my $phase = defined $marker->{'phase'} ? $marker->{'phase'} : '';
	if ($phase eq 'files') {
		my $id = &rotation_files_job_ensure($before);
		return $id ? 1 : 0;
	}
	return 0 if $phase eq 'pushing';
	my $id = eval { &minion_grabber()->enqueue('key_reseal' => [ { before => $before, rotation => 1 } ] => { retries => 2 }) };
	&rotation_marker_update({ key_job => $id }) if $id;
	return $id ? 1 : 0;
}

# The pending marker as a hash, or undef when there is none (or it is not the
# JSON this build writes). One read, one decode: callers share it rather than
# draining the row twice.
sub rotation_marker_read {
	my $rows = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_pending', device => 'all' });
	my $r = ($rows && $rows->hashes) || [];
	return undef unless $r->[0] && defined $r->[0]{'value'} && length $r->[0]{'value'};
	my $marker = eval { decode_json($r->[0]{'value'}) };
	return ref $marker eq 'HASH' ? $marker : undef;
}

# Merge fields into the pending marker in place. This is how the phase, the
# sweep's totals and a job id reach the screens. It never creates a marker: a
# rotation that has already finished (its file job cleared the marker) must not
# be resurrected by a late job-id write.
sub rotation_marker_update {
	my ($fields) = @_;
	return unless ref $fields eq 'HASH';
	my $now = &rightNow();
	my $rows = &db_select('settings', ['rowid','value'], { app => '__president', setting => 'rotation_pending', device => 'all' });
	my $r = ($rows && $rows->hashes) || [];
	my $row = $r->[0];
	return undef unless $row;
	my $marker = {};
	if (defined $row->{'value'} && length $row->{'value'}) {
		my $got = eval { decode_json($row->{'value'}) };
		$marker = $got if ref $got eq 'HASH';
	}
	$marker->{$_} = $fields->{$_} for keys %{$fields};
	my $value = encode_json($marker);
	&db_update('settings', { value => $value, timestamp => $now, server_time => $now }, { rowid => $row->{'rowid'} });
	return $marker;
}

# The database half of a rotation's counts. The marker is the source while it
# exists: a file job can start before the database sweep has written its totals
# (the pull path), and an all-zero progress row must not be mistaken for the
# answer. Only when the marker is already gone does the progress row serve as
# the last resort.
sub rotation_counts_read {
	my $marker = &rotation_marker_read();
	if ($marker) {
		my %counts;
		if (ref $marker->{'counts'} eq 'HASH') {
			$counts{$_} = $marker->{'counts'}{$_} for grep { defined $marker->{'counts'}{$_} } qw(settings security links);
		}
		return \%counts;
	}
	my %counts;
	my $prow = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_progress', device => 'all' });
	my $p = ($prow && $prow->hashes) || [];
	if ($p->[0] && defined $p->[0]{'value'}) {
		my $d = eval { decode_json($p->[0]{'value'}) };
		$counts{$_} = $d->{$_} for grep { ref $d eq 'HASH' && defined $d->{$_} } qw(settings security links);
	}
	return \%counts;
}

# Where a resumed walk picks up. The progress row is the only place a sliced
# walk records its cursor, and starting the next slice over from the first file
# is how a restart turned one sweep into hours of decrypting the whole library
# again. A cursor is only this rotation's when it was written after the marker.
sub rotation_resume_cursor {
	my ($progress, $before) = @_;
	return '' unless ref $progress eq 'HASH';
	return '' unless (($progress->{'phase'} // '') eq 'files');
	my $cursor = $progress->{'cursor'};
	return '' unless defined $cursor && length $cursor;
	my $at = $progress->{'at'};
	if (defined $before && length $before && defined $at && length $at && $at < $before) {
		return '';
	}
	return $cursor;
}

# Whether this is the last slice: the walk is over, no follow-up was queued, it
# was not cancelled, and the database sweep it belongs to is not still running.
# A slice that ran out of time is the end when its follow-up could not be queued
# (or the cap was reached) - otherwise the marker outlives the walk and every
# later resume starts it from the top.
sub rotation_walk_finished {
	my ($rotation, $followed, $cancelled, $nofollow, $key_running) = @_;
	return 0 unless $rotation;
	return 0 if $followed || $cancelled || $nofollow || $key_running;
	return 1;
}

# Make sure one tagged folder walk is on the queue and name it in the marker.
# A job already active or waiting is reused; a finished walk is replaced. The
# controller loop does not call this (it drives the job itself).
sub rotation_files_job_ensure {
	my ($before) = @_;
	$before = 0 unless defined $before;
	my $minion = eval { &minion_grabber() };
	my $marker = &rotation_marker_read() || {};
	my $files_id = (defined $marker->{'files_job'} && length $marker->{'files_job'}) ? $marker->{'files_job'} : undef;
	if ($minion && defined $files_id) {
		my $job = eval { $minion->job($files_id) };
		if ($job) {
			my $state = eval { ($job->info || {})->{'state'} } // '';
			return $files_id if $state =~ /^(?:active|inactive)$/;
		}
	}
	if ($minion) {
		my $jobs = eval { $minion->backend->list_jobs(0, 100, { tasks => [ 'folders_reseal' ], states => [ 'active', 'inactive' ] })->{'jobs'} } || [];
		foreach my $job ( @{$jobs} ) {
			next unless ref $job eq 'HASH' && defined $job->{'id'} && length $job->{'id'};
			&rotation_marker_update({ phase => 'files', files_job => $job->{'id'} });
			return $job->{'id'};
		}
	}
	my $after = '';
	my $pr = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_progress', device => 'all' });
	my $prow = $pr ? $pr->hashes->[0] : undef;
	if ($prow && defined $prow->{'value'} && length $prow->{'value'}) {
		my $progress = eval { decode_json($prow->{'value'}) };
		$after = &rotation_resume_cursor($progress, $before);
	}
	my %args = ( before => $before, budget => 600, rotation => 1 );
	$args{'after'} = $after if length $after;
	my $id = eval { &minion_grabber()->enqueue('folders_reseal' => [ \%args ] => { attempts => 2 }) };
	&rotation_marker_update({ phase => 'files', files_job => $id }) if $id;
	return $id;
}

# The one row a screen reads while a rotation runs: the phase, the file walk's
# cursor and the counts so far. Updated in place, so the marker and the last
# row stay the only two pieces of rotation state a restart has to reconcile.
sub rotation_progress_write {
	my ($fields) = @_;
	return unless ref $fields eq 'HASH';
	my $now = &rightNow();
	my $rows = &db_select('settings', ['rowid','value'], { app => '__president', setting => 'rotation_progress', device => 'all' });
	my $r = ($rows && $rows->hashes) || [];
	my $row = $r->[0];
	my $prev = {};
	if ($row && defined $row->{'value'} && length $row->{'value'}) {
		my $got = eval { decode_json($row->{'value'}) };
		$prev = $got if ref $got eq 'HASH';
	}
	# A caller may name only the field it changed (the push says 'pushing'); the
	# sweep's totals and the file count then survive from the row before it.
	my $pick = sub {
		my ($key, $default) = @_;
		return $fields->{$key} if defined $fields->{$key};
		return $prev->{$key} if defined $prev->{$key};
		return $default;
	};
	my $value = encode_json({
		phase => $pick->('phase', 'unknown'),
		cursor => $pick->('cursor', ''),
		resealed => $pick->('resealed', 0),
		files => $pick->('files', 0),
		settings => $pick->('settings', 0),
		security => $pick->('security', 0),
		links => $pick->('links', 0),
		at => $fields->{'at'} || $now,
	});
	if ($row) {
		&db_update('settings', { value => $value, timestamp => $now, server_time => $now }, { rowid => $row->{'rowid'} });
	}
	else {
		&db_insert('settings', { app => '__president', setting => 'rotation_progress', device => 'all', value => $value, timestamp => $now, server_time => $now });
	}
	return $value;
}

# The record a screen shows under "last completed". Writing it also retires the
# progress row: a finished rotation leaves nothing to poll.
sub rotation_last_write {
	my ($fields) = @_;
	$fields = {} unless ref $fields eq 'HASH';
	my $now = &rightNow();
	my $value = encode_json({
		at => $fields->{'at'} || $now,
		settings => $fields->{'settings'} || 0,
		security => $fields->{'security'} || 0,
		links => $fields->{'links'} || 0,
		files => $fields->{'files'} || 0,
	});
	my $rows = &db_select('settings', ['rowid'], { app => '__president', setting => 'rotation_last', device => 'all' });
	my $row = $rows ? $rows->hashes->[0] : undef;
	if ($row) {
		&db_update('settings', { value => $value, timestamp => $now, server_time => $now }, { rowid => $row->{'rowid'} });
	}
	else {
		&db_insert('settings', { app => '__president', setting => 'rotation_last', device => 'all', value => $value, timestamp => $now, server_time => $now });
	}
	&db_delete('settings', { app => '__president', setting => 'rotation_progress', device => 'all' });
	return $value;
}

# The rotation as a screen reads it: one cheap pass over the marker, the
# controller's progress row and the queue's own notes. It never walks files.
# A marker written by an older build carries no job ids and no push flag; both
# are optional here, so it still answers.
sub rotation_status {
	my $controller = (defined $device && length $device) ? ($device eq 'controller' ? 1 : 0)
		: ((eval { &device_setter() } // '') eq 'controller' ? 1 : 0);
	my $status = {
		pending => 0, before => undef, push => 0, phase => 'unknown',
		controller => $controller ? 1 : 0,
		key_reseal => undef, folders_reseal => undef,
		progress => undef, counts => {}, last => undef,
	};
	my ($key_id, $files_id);
	my $marker_doc;
	my $rows = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_pending', device => 'all' });
	my $row = $rows ? $rows->hashes->[0] : undef;
	if ($row && defined $row->{'value'} && length $row->{'value'}) {
		$status->{'pending'} = 1;
		my $marker = eval { decode_json($row->{'value'}) };
		if (ref $marker eq 'HASH') {
			$marker_doc = $marker;
			$status->{'before'} = $marker->{'before'} if defined $marker->{'before'};
			$status->{'push'} = $marker->{'push'} ? 1 : 0;
			$key_id = $marker->{'key_job'} if defined $marker->{'key_job'} && length $marker->{'key_job'};
			$files_id = $marker->{'files_job'} if defined $marker->{'files_job'} && length $marker->{'files_job'};
			my $named = defined $marker->{'phase'} ? $marker->{'phase'} : '';
			$status->{'phase'} = $named =~ /^(?:queued|sweeping|files|pushing|done|unknown)$/ ? $named : 'queued';
		}
	}
	# the controller's own progress row
	my $prow = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_progress', device => 'all' });
	my $ph = ($prow && $prow->hashes) || [];
	my $progress = ($ph->[0] && defined $ph->[0]{'value'}) ? eval { decode_json($ph->[0]{'value'}) } : undef;
	$progress = undef unless ref $progress eq 'HASH';

	# the queue's jobs, by the ids the marker carries or, for an older marker,
	# by task name
	my $minion = eval { &minion_grabber() };
	my $job_state = sub {
		my ($id) = @_;
		return undef unless $minion && defined $id && length $id;
		my $job = eval { $minion->job($id) };
		return undef unless $job;
		my $info = eval { $job->info } || {};
		my $notes = ref $info->{'notes'} eq 'HASH' ? $info->{'notes'} : {};
		return {
			id => "$id",
			state => $info->{'state'},
			progress => $notes->{'progress'},
			cursor => $notes->{'cursor'},
			result => ref $info->{'result'} eq 'HASH' ? $info->{'result'} : {},
		};
	};
	$status->{'key_reseal'} = $job_state->($key_id) if $key_id;
	$status->{'folders_reseal'} = $job_state->($files_id) if $files_id;
	if ($status->{'pending'} && !$key_id && !$files_id && $minion) {
		my $list = eval { $minion->backend->list_jobs(0, 50, { tasks => [ 'key_reseal', 'folders_reseal', 'key_push' ] })->{'jobs'} } || [];
		foreach my $job ( @{$list} ) {
			next unless ref $job eq 'HASH';
			my $notes = ref $job->{'notes'} eq 'HASH' ? $job->{'notes'} : {};
			my $entry = {
				id => $job->{'id'},
				state => $job->{'state'},
				progress => $notes->{'progress'},
				cursor => $notes->{'cursor'},
				result => ref $job->{'result'} eq 'HASH' ? $job->{'result'} : {},
			};
			my $task = $job->{'task'} || '';
			if ($task eq 'key_reseal' && !$status->{'key_reseal'}) { $status->{'key_reseal'} = $entry; }
			elsif ($task eq 'folders_reseal' && !$status->{'folders_reseal'}) { $status->{'folders_reseal'} = $entry; }
		}
	}

	# counts: the database sweep's totals and how far the file walk has got
	my $counts = {};
	if (ref $status->{'key_reseal'} eq 'HASH' && ref $status->{'key_reseal'}{'result'} eq 'HASH') {
		my $r = $status->{'key_reseal'}{'result'};
		$counts->{$_} = $r->{$_} for grep { defined $r->{$_} } qw(settings security links);
	}
	if (ref $status->{'folders_reseal'} eq 'HASH' && ref $status->{'folders_reseal'}{'result'} eq 'HASH') {
		my $r = $status->{'folders_reseal'}{'result'};
		$counts->{$_} = $r->{$_} for grep { defined $r->{$_} } qw(resealed current unopened files);
	}
	if ($progress) {
		for my $k (qw(resealed files settings security links)) {
			$counts->{$k} = $progress->{$k} if !defined $counts->{$k} && defined $progress->{$k};
		}
	}
	if ($marker_doc && ref $marker_doc->{'counts'} eq 'HASH') {
		for my $k (qw(settings security links)) {
			$counts->{$k} = $marker_doc->{'counts'}{$k} if !defined $counts->{$k} && defined $marker_doc->{'counts'}{$k};
		}
	}
	$status->{'counts'} = $counts;

	# phase: the progress row speaks for a controller; the queue's task states
	# for everyone else. A marker with no visible work is simply queued.
	if ($status->{'pending'}) {
		if ($progress && defined $progress->{'phase'} && length $progress->{'phase'}) {
			$status->{'phase'} = $progress->{'phase'};
		}
		elsif (ref $status->{'key_reseal'} eq 'HASH' && ($status->{'key_reseal'}{'state'} // '') =~ /^(?:active|inactive)$/) {
			$status->{'phase'} = 'sweeping';
		}
		elsif (ref $status->{'folders_reseal'} eq 'HASH' && ($status->{'folders_reseal'}{'state'} // '') =~ /^(?:active|inactive)$/) {
			$status->{'phase'} = 'files';
		}
		elsif ($status->{'push'}) {
			$status->{'phase'} = 'pushing';
		}
	}

	# the sentence the screen shows
	if (ref $status->{'folders_reseal'} eq 'HASH' && defined $status->{'folders_reseal'}{'progress'} && length $status->{'folders_reseal'}{'progress'}) {
		$status->{'progress'} = $status->{'folders_reseal'}{'progress'};
	}
	elsif ($progress && ($progress->{'phase'} // '') eq 'files') {
		$status->{'progress'} = 're-sealing ' . ($progress->{'resealed'} || 0) . ' of ' . ($progress->{'files'} || 0) . ' files';
	}
	elsif (ref $status->{'key_reseal'} eq 'HASH' && defined $status->{'key_reseal'}{'progress'} && length $status->{'key_reseal'}{'progress'}) {
		$status->{'progress'} = $status->{'key_reseal'}{'progress'};
	}
	elsif ($progress && ($progress->{'phase'} // '') eq 'sweeping') {
		$status->{'progress'} = 're-sealing the database';
	}
	elsif ($progress && ($progress->{'phase'} // '') eq 'pushing') {
		$status->{'progress'} = 'handing the new key to the linked machines';
	}

	# the last completed rotation
	my $lrow = &db_select('settings', ['value'], { app => '__president', setting => 'rotation_last', device => 'all' });
	my $lh = ($lrow && $lrow->hashes) || [];
	my $lvalue = $lh->[0] ? $lh->[0]{'value'} : undef;
	if (defined $lvalue && length $lvalue) {
		my $last = eval { decode_json($lvalue) };
		$status->{'last'} = $last if ref $last eq 'HASH';
	}
	$status->{'phase'} = 'done' if !$status->{'pending'} && $status->{'last'};
	return $status;
}

# --- legacy seals -------------------------------------------------------------
# A sweep for values left from the era when encrypter sealed the outer layer
# under the empty passphrase (md5(''), public knowledge): out in the open to
# anyone holding a copy of the database. Unlike rotation this changes no key -
# each value is upgraded to the key this machine already holds - so it is safe
# on any machine at any time, idempotent, and cheap where none are left. The
# mesh form asks every linked machine to run its own, over the signed peer
# rail: nothing secret crosses, only signatures.
sub legacy_reseal {
	my $K = &suds_grabber();
	return { ok => 0, error => 'no key on this machine' } unless $K;
	my $counts = { settings => 0, security => 0, links => 0 };
	my $settings = &db_select('settings', ['rowid','setting','value'], {})->hashes;
	foreach my $row ( @{$settings} ) {
		my $re = &legacy_reseal_value($row->{'value'}, $K);
		next unless defined $re;
		&db_update('settings', { value => $re }, { rowid => $row->{'rowid'} });
		$counts->{settings}++;
	}
	# padlock and door hold no key material (upgrading the door would break it:
	# it must keep opening with the typed password alone); level 1 is the canary,
	# which has its own reseal - the same filter rotation uses
	my $secs = &db_select('security', ['rowid','level','credential'], {})->hashes;
	foreach my $row ( @{$secs} ) {
		next if $row->{'level'} eq 'padlock' || $row->{'level'} eq 'door' || $row->{'level'} eq '1';
		my $re = &legacy_reseal_value($row->{'credential'}, $K);
		next unless defined $re;
		&db_update('security', { credential => $re }, { rowid => $row->{'rowid'} });
		$counts->{security}++;
	}
	my $links = &db_select('neighbour_link', ['rowid','credential'], {})->hashes;
	foreach my $row ( @{$links} ) {
		my $re = &legacy_reseal_value($row->{'credential'}, $K);
		next unless defined $re;
		&db_update('neighbour_link', { credential => $re }, { rowid => $row->{'rowid'} });
		$counts->{links}++;
	}
	return { ok => 1, settings => $counts->{settings}, security => $counts->{security}, links => $counts->{links} };
}

# Ask one linked machine to upgrade its own legacy values (its route runs the
# same local sweep) and hand back the counts. A machine that has not caught up
# with this code yet simply fails to answer.
sub legacy_reseal_peer_one {
	my ($rm) = @_;
	return unless $rm && $rm->{'signatorial'};
	my $manager = $rm->{'manager'};
	$manager = 'https://' . $rm->{'ip'} . ':' . ($rm->{'port'} || '45545') unless $manager;
	return unless $manager;
	my ($secure_manager, $verified) = &subs::peer_secure_url($rm, $manager);
	$manager = $secure_manager if $verified;
	my $ua = Mojo::UserAgent->new();
	$ua->max_response_size(0);
	if ($verified) { &subs::peer_tls_verify($ua) } else { $ua->insecure(1) }
	$ua->on(start => sub { my ($ua, $tx) = @_; &peer_sign_request($tx->req); });
	my $url = $manager . '/manager/legacy_reseal?signatorial=' . &signatorial_designer();
	my $res = eval { $ua->inactivity_timeout(15)->get($url)->result };
	return unless $res && $res->is_success;
	my $json = eval { decode_json $res->body };
	return unless $json && $json->{'ok'};
	return $json;
}

# Ask one linked machine for the keys its security table still holds, sealed to a
# one-time secret this process made. The answer is secret, so unlike the reseal
# request it requires the verified peer listener: the one-time seal travels in
# the URL and the keys come back under it, so an unverified rail is refused
# rather than trusted.
sub legacy_keys_peer {
	my ($rm, $seal) = @_;
	return unless $rm && $rm->{'signatorial'};
	return unless defined $seal && length $seal;
	my $manager = $rm->{'manager'};
	$manager = 'https://' . $rm->{'ip'} . ':' . ($rm->{'port'} || '45545') unless $manager;
	return unless $manager;
	my ($secure_manager, $verified) = &subs::peer_secure_url($rm, $manager);
	return unless $verified;
	my $ua = Mojo::UserAgent->new();
	$ua->max_response_size(0);
	return unless &subs::peer_tls_verify($ua);
	$manager = $secure_manager;
	$ua->on(start => sub { my ($ua, $tx) = @_; &peer_sign_request($tx->req); });
	my $url = $manager . '/manager/legacy_keys?signatorial=' . &signatorial_designer() . '&seal=' . url_escape($seal);
	my $res = eval { $ua->inactivity_timeout(20)->get($url)->result };
	return unless $res && $res->is_success;
	my $json = eval { decode_json $res->body } || {};
	return unless $json->{'ok'} && defined $json->{'sealed'} && length $json->{'sealed'};
	my $payload = &subs::note_decrypter($seal, $json->{'sealed'});
	return unless defined $payload && length $payload;
	my $keys = eval { decode_json($payload) };
	return ref $keys eq 'ARRAY' ? $keys : undef;
}

# Every linked machine's candidates, deduped. A peer that is offline or still on
# a build without the route simply contributes nothing.
sub legacy_keys_mesh {
	my ($only, $fetch) = @_;
	$fetch = \&legacy_keys_peer unless ref $fetch eq 'CODE';
	my $me = &signatorial_designer();
	my %seen;
	my @keys;
	my $rms = &db_select('remote_machines')->hashes || [];
	foreach my $rm ( @{$rms} ) {
		my $rsig = $rm->{'signatorial'};
		next unless $rsig && $rsig ne $me;
		next if $only && $rsig ne $only;
		next unless $rm->{'manager'} || $rm->{'ip'};
		my $seal = &code_chars_make(40);
		my $got = eval { $fetch->($rm, $seal) };
		foreach my $k ( @{ $got || [] } ) {
			push @keys, $k if defined $k && length $k && !$seen{$k}++;
		}
	}
	return \@keys;
}

sub legacy_reseal_mesh {
	my $me = &signatorial_designer();
	my $rms = &db_select('remote_machines')->hashes || [];
	my $summary = { asked => 0, ok => 0, failed => 0, upgraded => 0 };
	foreach my $rm ( @{$rms} ) {
		my $rsig = $rm->{'signatorial'};
		next unless $rsig && $rsig ne $me;
		next unless $rm->{'manager'} || $rm->{'ip'};
		$summary->{asked}++;
		my $got = eval { &legacy_reseal_peer_one($rm) };
		if ($got) {
			$summary->{ok}++;
			$summary->{upgraded} += ($got->{'settings'} || 0) + ($got->{'security'} || 0) + ($got->{'links'} || 0);
		}
		else { $summary->{failed}++; }
	}
	return $summary;
}

# The pre-vault login key. Before v0.1.283 the person picked a picture and typed
# numerics, and the suds was their interleaving: for each typed character, three
# points in the picture's base64 (the low, middle and upper third, divided by the
# position) contribute two bytes, then the character itself. A login with no
# picture used the numerics alone. The picture must be the exact file the login
# uploaded - a re-encoded copy has different bytes and therefore a different key.
sub login_picture_secret {
	my ($password, @pictures) = @_;
	return undef unless defined $password && length $password;
	return $password unless scalar @pictures;
	my @numerics = split //, $password;
	my $count = scalar @numerics;
	my $secret = '';
	foreach my $bytes ( @pictures ) {
		return undef if defined $bytes && length($bytes) > 10_000_000;
		my $ass = encode_base64($bytes // '', '');
		$ass =~ s/\\\n//gi;
		my @asset = split //, $ass;
		my $size = scalar @asset;
		my $mid = $size / 2;
		my $low_mid = $size * .3333;
		my $up_mid = $size * .6666;
		for (my $i = 1; $i <= $count; $i++) {
			foreach my $nm ( ($low_mid, $mid, $up_mid) ) {
				my $n = ($nm / $i);
				if ($n =~ /\./) { my @s = split /\./, $n; $n = $s[0]; }
				$secret .= ($asset[$n + $i] // '') . ($asset[$n + $i - 5] // '');
			}
			$secret .= $numerics[$i - 1];
		}
	}
	return $secret;
}

sub suds_grabber {
	my $duty_time = &subs::setting_grabber({ app => '__president', setting => 'remote_duty' });
	if (( !$gb::suds || $duty_time eq '' || !$duty_time || $duty_time != $gb::duty_time || !$gb::duty_time)) {
		my ($vault) = &vault_read();
		my ($legacy) = &legacy_suds();
		my $suds;
		if ($vault && &suds_current($vault)) {
			# the steady state: this machine's vault holds the current key
			$suds = $vault;
		}
		elsif ($legacy && &suds_current($legacy)) {
			# the first boot, or a key change made elsewhere: a ticket minted
			# under the current password wins and the vault is resealed to it
			$suds = $legacy;
			&vault_seed($suds, 1);
		}
		else {
			# A live image writes its unlock code beside the house on first
			# boot. The live-local session never passes through login_gate, so
			# this file is the only thing that can seed the vault there; the
			# canary judges it, and a stale or wrong file falls through.
			my $local = &local_code_suds();
			if ($local) {
				$suds = $local;
				&vault_seed($suds, 1);
			}
			else {
				# nothing local validates: a linked machine can hand the key over
				# (sealed to a one-time secret, over the signed peer rail)
				my $pulled = eval { &vault_pull_from_peer() };
				if ($pulled && &suds_current($pulled)) {
					$suds = $pulled;
					&vault_seed($suds, 1);
				}
				elsif ($vault || $legacy) {
					# no canary to judge by: keep the best thing this machine has
					$suds = $vault || $legacy;
					&vault_seed($suds, 1) unless $vault;
				}
			}
		}
		if ($suds) {
			&subs::setting_setter({ app => '__president', setting => 'remote_duty', value => $gb::duty_time });
			$gb::suds = $suds;
			return $suds;
		}
		return $gb::suds;
	}
	return $gb::suds;
}

# ---- a sealed value ---------------------------------------------------------
#
# A credential kept in `settings` or on a row is not a note: it is one short
# value a caller wants back as plaintext. These wrap it in the same JS1 envelope
# the note path uses, so a copy of the database without the vault gives nothing
# away. A value written before this build - plain, or sealed by an older path -
# still reads as it did. A machine with no key keeps the value as it is rather
# than losing it; the backfill seals it once the key is available.
sub secret_seal {
	my ($plain) = @_;
	return $plain unless defined $plain && length $plain;
	return $plain if index($plain, 'JS1:') == 0;
	my $key = eval { &suds_grabber() } || '';
	return $plain unless length $key;
	my $sealed = eval { &note_encrypter($key, $plain) };
	return (defined $sealed && length $sealed) ? $sealed : $plain;
}

sub secret_open {
	my ($value) = @_;
	return $value unless defined $value && length $value;
	return $value unless index($value, 'JS1:') == 0;
	my $key = eval { &suds_grabber() } || '';
	return $value unless length $key;
	my $plain = eval { &note_decrypter($key, $value) };
	return (defined $plain && length $plain) ? $plain : $value;
}

sub secret_setting_read {
	my ($app, $setting) = @_;
	return '' unless defined $app && defined $setting;
	return &secret_open(&setting_grabber({ app => $app, setting => $setting }));
}

# --- peer keys ---------------------------------------------------------------
# Every machine gets an Ed25519 keypair at first use (~/.peer.key, 0600, never
# in the database or a code sync). Requests between machines carry a timestamp,
# a nonce and a signature over method and path; once a peer's key is on file an
# unsigned request is refused, so a leaked address, cookie or signatorial is no
# longer enough to pull a backup or push code. The first verified contact pins
# the offered key to the peer's row (trust on first use).
sub peer_key_paths {
	my $key = &home('~/.peer.key');
	my $pub = &home('~/.peer.pub');
	unless (-e $key && -s $key > 0) {
		# The primary stays Ed25519 (the row named here), so an older peer reading
		# ~/.peer.pub still sees the key it knows; the hybrid's second half is
		# minted beside it by peer_mldsa_paths.
		my $row = &crypto_profile_row('peer_signature', 'ed25519');
		my $status = $row ? ($row->{'status'} // '') : '';
		my $alg = ($status eq 'current' || $status eq 'fallback') ? ($row->{'openssl_alg'} // '') : '';
		if ($alg =~ /^[A-Z0-9-]+$/) {
			system('openssl', 'genpkey', '-algorithm', $alg, '-out', $key) == 0;
			chmod 0600, $key if -e $key;
		}
	}
	unless (-e $pub && -s $pub > 0) {
		system('openssl', 'pkey', '-in', $key, '-pubout', '-out', $pub) == 0 if -e $key;
	}
	return ($key, $pub);
}

# The ML-DSA-65 half of this machine's peer key (the hybrid partner of
# ~/.peer.key). Minted beside the primary when the registry has the ml-dsa-65
# row and openssl supports it; a machine without openssl ML-DSA has no second
# half and signs as pure Ed25519 (the fallback row).
sub peer_mldsa_paths {
	my $key = &home('~/.peer.mldsa.key');
	my $pub = &home('~/.peer.mldsa.pub');
	my $row = &crypto_profile_row('peer_signature', 'ml-dsa-65');
	my $md_status = $row ? ($row->{'status'} // '') : '';
	return () unless $md_status eq 'current' && length($row->{'openssl_alg'} // '');
	my ($primary) = &peer_key_paths();
	return () unless -e $primary && -s $primary > 0;
	unless (-e $key && -s $key > 0) {
		my $alg = $row->{'openssl_alg'} // '';
		return () unless $alg =~ /^[A-Z0-9-]+$/;
		return () unless system('openssl', 'genpkey', '-algorithm', $alg, '-out', $key) == 0;
		chmod 0600, $key;
	}
	unless (-e $pub && -s $pub > 0) {
		system('openssl', 'pkey', '-in', $key, '-pubout', '-out', $pub) == 0 or return ($key, '');
	}
	return ($key, $pub);
}

sub peer_pubkey {
	my ($key, $pub) = &peer_key_paths();
	return unless -e $pub;
	return read_file($pub);
}

# The kind of a peer's PEM public key, read from its own SPKI through the
# registry (ed25519, ml-dsa-65 or legacy rsa-sha256). A key no readable row
# names answers undef and proves nothing.
sub peer_key_kind {
	my ($pubkey) = @_;
	my $row = &crypto_profile_pem_row('peer_signature', $pubkey);
	return $row ? $row->{'id'} : undef;
}

# The keys a peer request carries, mapped by their registry kind id from the
# PEM keys given (the primary and, for a hybrid peer, the ML-DSA-65 half).
sub peer_key_map {
	my (@pems) = @_;
	my %keys;
	foreach my $pem ( @pems ) {
		next unless defined $pem && length $pem;
		my $row = &crypto_profile_pem_row('peer_signature', $pem);
		next unless $row && length($row->{'id'} // '');
		$keys{$row->{'id'}} //= $pem;
	}
	return \%keys;
}

# The signature kind this machine sends: the current hybrid row when the second
# key is on file and valid, else the Ed25519 key alone.
sub peer_local_kind {
	my ($key, $pub) = &peer_key_paths();
	my ($ekey, $epub) = &peer_mldsa_paths();
	return 'ed25519' unless $ekey && $epub && -e $epub && -s $epub > 0;
	my $primary_pem = (-e $pub && -s $pub > 0) ? read_file($pub) : '';
	my $mldsa_pem = read_file($epub);
	my $keys = &peer_key_map($primary_pem, $mldsa_pem);
	return 'ed25519' unless $keys->{'ed25519'} && $keys->{'ml-dsa-65'};
	my $row = &crypto_profile_row('peer_signature', 'ed25519+ml-dsa-65');
	return ($row && $row->{'hybrid'}) ? $row->{'id'} : 'ed25519';
}

# Sign one message with one PEM private key through the openssl CLI (list form,
# no shell). Returns the raw signature bytes or ''. 
sub peer_sign_file {
	my ($key, $msg) = @_;
	return '' unless defined $key && length $key && -e $key && -s $key > 0;
	return '' unless defined $msg;
	my $msg_file = &peer_temp_file('sign_msg');
	my $sig_file = &peer_temp_file('sign_sig');
	write_file($msg_file, $msg);
	system('openssl', 'pkeyutl', '-sign', '-inkey', $key, '-rawin', '-in', $msg_file, '-out', $sig_file) == 0;
	my $sig = (-s $sig_file) ? read_file($sig_file) : '';
	unlink $msg_file, $sig_file;
	return $sig;
}

sub peer_sign_message {
	my ($method, $path_query, $ts, $nonce, $body_sha, $audience) = @_;
	return join "\n", ($method // ''), ($path_query // ''), ($ts // ''), ($nonce // ''), ($body_sha // ''), ($audience // '');
}

# The path+query a v2 signature covers, in the one form both ends rebuild
# identically. Mojo re-encodes a decoded space as '+' in path_query on the
# client but as '%20' on the server, so signing the reconstructed string
# refused every request whose query carries a space (the ticket mint's
# name=Jon%20Ferwerda: the desk answered denied while the signed retry
# looked fine). Canonical: the path as parsed, plus the decoded query
# pairs sorted and url_escape()d the same way here and on the peer.
# peer_verify also accepts the legacy raw path_query, so a peer still on
# the old signing verifies until it updates.
my $peer_canonical_path = sub {
	my ($url) = @_;
	return '' unless $url;
	my $path = $url->path // '';
	my $pairs = eval { $url->query->pairs } || [];
	$pairs = [] unless ref $pairs eq 'ARRAY';
	return $path unless @{$pairs};
	my @canon;
	for (my $i = 0; $i < @{$pairs}; $i += 2) {
		push @canon, url_escape($pairs->[$i] // '') . '=' . url_escape($pairs->[$i + 1] // '');
	}
	return $path . '?' . join('&', sort @canon);
};

# Name this machine and sign the request it is about to make. Attached to a
# peer user agent's start event, so every request on that rail is signed.
# The signing dance writes throwaway files (a message, a signature, a public
# key). They live in the app's own state dir on fresh File::Temp names, not on
# /tmp under a pseudo-random name: a phone without shred leaves /tmp names
# behind, and a leftover file the process cannot truncate turned every signed
# request into a 500 (a peer, found over the mesh), while a world-writable /tmp
# also lets a local name be pre-made as a symlink to clobber.
sub peer_temp_file {
	my ($tag) = @_;
	my $dir = &home('~/.president');
	unless (-d $dir) {
		eval { File::Path::make_path($dir) };
	}
	$dir = '/tmp' unless -d $dir;
	require File::Temp;
	my ($fh, $path) = File::Temp::tempfile('peer_' . ($tag || 'tmp') . '_XXXXXXXX', DIR => $dir, UNLINK => 0);
	close $fh if $fh;
	return $path;
}

sub peer_sign_request {
	my ($req) = @_;
	my ($key, $pub_file) = &peer_key_paths();
	return unless -e $key && -s $key > 0;
	# Time::HiRes overrides time() here, so whole seconds must be asked for:
	# the verifier reads the header back with /^\d+$/ and a fractional stamp
	# (1791953166.531) was refused on every hook-signed request.
	my $ts = int(time());
	my $nonce = &random_string_creator(24);
	# The signature covers the body and the host it is addressed to, so an
	# on-path relay cannot swap the payload or replay it at another machine.
	my $body_sha = &sha256_hex($req->body // '');
	my $audience = $req->url->host // '';
	my $msg = &peer_sign_message($req->method, $peer_canonical_path->($req->url), $ts, $nonce, $body_sha, $audience);
	my $sig = &peer_sign_file($key, $msg);
	my $pub = &peer_pubkey();
	my $kind = 'ed25519';
	my $mldsa_pub = '';
	if ($sig && $pub && &peer_local_kind() eq 'ed25519+ml-dsa-65') {
		my ($ekey, $epub_file) = &peer_mldsa_paths();
		my $second = ($ekey && -e $ekey && -s $ekey > 0) ? &peer_sign_file($ekey, $msg) : '';
		my $epub = ($epub_file && -e $epub_file && -s $epub_file > 0) ? read_file($epub_file) : '';
		my $md_row = &crypto_profile_row('peer_signature', 'ml-dsa-65');
		my $md_len = $md_row ? ($md_row->{'sig_len'} // 0) : 0;
		if ($md_len && length($second) == $md_len && length($epub) && &peer_key_kind($epub) eq 'ml-dsa-65') {
			$sig .= $second;
			$mldsa_pub = $epub;
			$kind = 'ed25519+ml-dsa-65';
		}
	}
	if ($sig && $pub) {
		$req->headers->header('X-Peer-Timestamp', $ts);
		$req->headers->header('X-Peer-Nonce', $nonce);
		$req->headers->header('X-Peer-Sig-Version', '2');
		$req->headers->header('X-Peer-Body-Sha256', $body_sha);
		$req->headers->header('X-Peer-Audience', $audience);
		$req->headers->header('X-Peer-Signature', encode_base64($sig, ''));
		$req->headers->header('X-Peer-Key', encode_base64($pub, ''));
		$req->headers->header('X-Peer-Key-Kind', $kind);
		$req->headers->header('X-Peer-Key-MLDSA', encode_base64($mldsa_pub, '')) if length $mldsa_pub;
	}
	return 1;
}

# Sign an arbitrary blob with this machine's peer key. The LAN presence beacon
# uses it: a datagram cannot carry HTTP headers, and an unsigned discovery could
# redirect a known peer's address.
sub peer_sign_blob {
	my ($msg) = @_;
	my ($key) = &peer_key_paths();
	return '' unless -e $key && -s $key > 0;
	my $msg_file = &peer_temp_file('blob_msg');
	my $sig_file = &peer_temp_file('blob_sig');
	write_file($msg_file, $msg);
	my $sign_command = 'openssl pkeyutl -sign -inkey ' . &subs::shell_quote($key) . ' -rawin -in ' . &subs::shell_quote($msg_file) . ' -out ' . &subs::shell_quote($sig_file) . ' 2>/dev/null';
	`$sign_command`;
	my $sig = (-s $sig_file) ? read_file($sig_file) : '';
	unlink $msg_file, $sig_file;
	return $sig ? encode_base64($sig, '') : '';
}

# Verify one v2 peer signature. Crypt::PK::RSA (CryptX) checks it in this
# process, which is what the handshake needs: every probe used to write three
# temp files and fork `openssl pkeyutl`, and each peer calls the route every few
# minutes. A machine without CryptX falls back to that same openssl command, so
# the wire format does not change. `pkeyutl -rawin` signs RSASSA-PKCS1-v1_5 over
# SHA-256; verify_message's own default is PSS, hence the explicit 'v1.5'.
sub peer_verify_signature {
	my ($pubkey, $sig, $msg) = @_;
	return 0 unless defined $pubkey && length $pubkey;
	return 0 unless defined $sig && length $sig;
	return 0 unless defined $msg;

	# The key's own SPKI names its algorithm; only a kind the registry still
	# reads (Ed25519, or a legacy pinned RSA key) may verify a peer signature.
	my $row = &crypto_profile_pem_row('peer_signature', $pubkey);
	return 0 unless $row;
	if (($row->{'id'} // '') eq 'rsa-sha256') {
		my $in_process = eval {
			require Crypt::PK::RSA;
			my $pk = Crypt::PK::RSA->new(\$pubkey);
			$pk ? ($pk->verify_message($sig, $msg, 'SHA256', 'v1.5') ? 1 : 0) : undef;
		};
		return $in_process ? 1 : 0 if defined $in_process;
	}

	my $msg_file = &peer_temp_file('verify_msg');
	my $sig_file = &peer_temp_file('verify_sig');
	my $key_file = &peer_temp_file('verify_pub');
	write_file($msg_file, $msg);
	write_file($sig_file, $sig);
	write_file($key_file, $pubkey);
	my $ok = system('openssl pkeyutl -verify -pubin -inkey ' . &subs::shell_quote($key_file) . ' -rawin -in ' . &subs::shell_quote($msg_file) . ' -sigfile ' . &subs::shell_quote($sig_file) . ' >/dev/null 2>&1') == 0;
	unlink $msg_file, $sig_file, $key_file;
	return $ok ? 1 : 0;
}

# Verify a hybrid peer signature: the raw component signatures one after the
# other (in the row's components order), each against its own key's PEM, and
# every half must verify (crypto_profile_hybrid_ok). One half alone, a short
# signature or a failed half refuses the request.
sub peer_verify_hybrid {
	my ($row, $keys, $sig, $msg) = @_;
	return 0 unless ref $row eq 'HASH' && $row->{'hybrid'};
	return 0 unless ref $keys eq 'HASH' && defined $sig && defined $msg;
	my $want = $row->{'components'};
	return 0 unless ref $want eq 'ARRAY' && @{$want};
	my %parts;
	my $off = 0;
	foreach my $id ( @{$want} ) {
		my $crow = &crypto_profile_row('peer_signature', $id);
		my $len = $crow ? ($crow->{'sig_len'} // 0) : 0;
		my $key = $keys->{$id} // '';
		return 0 unless $len && length $key;
		return 0 unless length($sig) >= $off + $len;
		$parts{$id} = &peer_verify_signature($key, substr($sig, $off, $len), $msg);
		$off += $len;
	}
	return 0 unless $off == length $sig;
	return &crypto_profile_hybrid_ok($row, \%parts) ? 1 : 0;
}

# The server half: is this request really from the peer it claims, is the body
# the one that was signed, was it addressed here, and has the nonce not been
# seen? A v2 signature binds method, path, stamp, nonce, body digest and
# recipient; an older signature cannot prove the body or the recipient and is
# refused. A first contact may offer its key, but only with a v2 signature.

sub peer_verify {
	my ($c, $rm) = @_;
	# Persist a verified pin or upgrade on the row that actually holds the peer:
	# a direct remote_machines row is matched by its uuid, while a hub-published
	# mirror entry is not a row here - its copy inside the hub row's `mirrors`
	# blob is updated instead, because the uuid update matches no row (job
	# 00001379). A closure, not a domain sub: it belongs to peer_verify alone.
	my $pin_store = sub {
		my ($fields) = @_;
		return 0 unless ref $rm eq 'HASH' && ref $fields eq 'HASH';
		my $uuid = $rm->{'uuid'} // '';
		my $res = length($uuid) ? eval { &db_update('remote_machines', $fields, { uuid => $uuid }) } : 0;
		my $rows = (ref($res) && $res->can('rows')) ? ($res->rows || 0) : 0;
		return $rows if $rows;
		my $sig = $rm->{'signatorial'} // '';
		return 0 unless length $sig;
		my $hub_rows = eval { &db_select('remote_machines')->hashes };
		$hub_rows = [] unless ref($hub_rows) && reftype($hub_rows) eq 'ARRAY';
		my $updated = 0;
		for my $hub ( @{$hub_rows} ) {
			next unless ref $hub eq 'HASH' && $hub->{'mirrors'};
			my $list = eval { decode_json $hub->{'mirrors'} };
			next unless ref $list eq 'ARRAY';
			my $changed = 0;
			for my $entry ( @{$list} ) {
				next unless ref $entry eq 'HASH';
				next unless ($entry->{'signatorial'} // '') eq $sig;
				next if length($uuid) && (($entry->{'uuid'} // '') ne $uuid);
				for my $key ( keys %{$fields} ) {
					next if $key eq 'server_time';
					$entry->{$key} = $fields->{$key};
				}
				$changed = 1;
			}
			next unless $changed;
			my $where = length($hub->{'signatorial'} // '') ? { signatorial => $hub->{'signatorial'} } : { uuid => $hub->{'uuid'} };
			&db_update('remote_machines', { mirrors => encode_json($list) }, $where);
			$updated++;
		}
		return $updated;
	};
	return 0 unless $rm && $rm->{'signatorial'};
	# The app gate can verify the caller before the route does. Its success has
	# already spent the nonce, so a second call for the same row answers from
	# that result instead of refusing a request the house just accepted.
	my $verified = $c->stash('peer_verified_key');
	# The signatorial is what a roster row and the hub's `mirrors` entry for the
	# same machine share; the uuid is a row name, and a mirror entry carries the
	# device's own uuid, which the receiving roster has never seen. A route that
	# resolves the caller afterwards can only find the row by the signatorial, so
	# that is the half to keep - and peer_allows accepts either.
	my $row_key = $rm->{'signatorial'} || $rm->{'uuid'};
	# either half of the row's identity counts: the gate proves a direct row by
	# its uuid and a mirror entry by its signatorial (see peer_allows)
	if ($verified && length $verified) {
		foreach my $key ( ($rm->{'uuid'} // ''), ($rm->{'signatorial'} // '') ) {
			return 1 if length $key && $verified eq $key;
		}
	}
	my $stored = $rm->{'pubkey'} // '';
	my $ts = $c->req->headers->header('X-Peer-Timestamp');
	my $nonce = $c->req->headers->header('X-Peer-Nonce');
	my $b64sig = $c->req->headers->header('X-Peer-Signature');
	my $b64key = $c->req->headers->header('X-Peer-Key');
	# A signature is mandatory. A first contact may offer its own key in
	# X-Peer-Key (pinned below on success), so a keyless row can still enrol,
	# but an unsigned request is never proof of anything.
	return 0 unless $ts && $nonce && $b64sig;
	return 0 unless $ts =~ /^\d+$/ && abs(time() - $ts) <= 600;
	return 0 unless $nonce && $nonce =~ /^[A-Za-z0-9]{8,64}$/;
	# Version 2 binds the body and the recipient. An older signature cannot
	# prove either, so it is not accepted: every peer must run this version.
	return 0 unless ($c->req->headers->header('X-Peer-Sig-Version') // '') eq '2';
	my $body_sha = $c->req->headers->header('X-Peer-Body-Sha256') // '';
	return 0 unless $body_sha =~ /\A[0-9a-f]{64}\z/;
	return 0 unless &secure_compare($body_sha, &sha256_hex($c->req->body // ''));
	my $audience = $c->req->headers->header('X-Peer-Audience') // '';
	my $aud_norm = lc $audience;
	$aud_norm =~ s/:\d+$//;
	my $here = lc($c->req->url->base->host // '');
	return 0 unless length $here && $aud_norm eq $here;
	my $pubkey = $stored;
	$pubkey = eval { decode_base64 $b64key } if (!$pubkey && $b64key);
	return 0 unless $pubkey && index($pubkey, '-----BEGIN PUBLIC KEY-----') == 0;
	my $sig = eval { decode_base64 $b64sig } || '';
	return 0 unless length $sig;
	# The peer's signature kind: the pinned row records it (a row written before
	# the column existed is read from its pinned key's own SPKI); a first contact
	# names it in X-Peer-Key-Kind or it is read from the offered key.
	my $offered_kind = $c->req->headers->header('X-Peer-Key-Kind') // '';
	my $b64mldsa = $c->req->headers->header('X-Peer-Key-MLDSA') // '';
	my $offered_mldsa = length($b64mldsa) ? (eval { decode_base64 $b64mldsa } || '') : '';
	my $stored_kind = $rm->{'pubkey_kind'} // '';
	$stored_kind = &peer_key_kind($stored) || '' unless length $stored_kind;
	# A peer pinned as a bare Ed25519 key (the row every machine carried before
	# the hybrid became the current peer_signature row) signs as the hybrid the
	# moment it mints its ML-DSA-65 half. Accepting that from the pinned Ed25519
	# identity is an upgrade, never a downgrade: the pinned key still proves the
	# Ed25519 half, and the ML-DSA-65 half is verified against the key the same
	# request offers before that key is pinned. Without this every row pinned
	# Ed25519-only answered 403 to a hybrid peer, which took the whole signed
	# peer rail (the in-app IDE claims/teams relay, house levels, peer login)
	# down as soon as a machine restarted with the S3 hybrid key.
	my $upgrade_hybrid = 0;
	if (length($stored) && length($stored_kind) && length($offered_kind) && $offered_kind ne $stored_kind) {
		$upgrade_hybrid = ($stored_kind eq 'ed25519' && $offered_kind eq 'ed25519+ml-dsa-65') ? 1 : 0;
		# No downgrade: a pinned peer keeps the kind its row records, so a hybrid
		# peer cannot fall back to a single Ed25519 signature by saying so.
		return 0 unless $upgrade_hybrid;
	}
	# A row may already pin an ML-DSA-65 half beside an Ed25519 kind (a
	# half-written row from an old sync). The upgrade never replaces a pinned
	# half: it is allowed only when the row has none or carries the key this
	# request offers; a different pinned half is accepted only under the hybrid
	# kind, verified against the pinned key (job 00001379).
	if ($upgrade_hybrid) {
		my $pinned_mldsa = $rm->{'pubkey_ml_dsa'} // '';
		if (length($pinned_mldsa) && (!length($offered_mldsa) || $pinned_mldsa ne $offered_mldsa)) {
			$upgrade_hybrid = 0;
			$stored_kind = 'ed25519+ml-dsa-65';
		}
	}
	my $kind = length($stored) ? ($upgrade_hybrid ? $offered_kind : $stored_kind) : ($offered_kind || &peer_key_kind($pubkey) || '');
	my $row = &crypto_profile_row('peer_signature', $kind);
	return 0 unless $row && &crypto_profile_allows($row, 'read');
	# On first contact the offered kind must be the kind the offered key's own
	# SPKI names (a hybrid checks both component keys below), so a request can
	# never pin a kind its key does not prove.
	if (!length($stored) && length($offered_kind)) {
		my $key_kind = &peer_key_kind($pubkey) || '';
		if ($row->{'hybrid'}) {
			return 0 unless $key_kind eq 'ed25519' || $key_kind eq 'ml-dsa-65';
		}
		else {
			return 0 unless $offered_kind eq $key_kind;
		}
	}
	my $mldsa = length($stored) ? ($upgrade_hybrid ? $offered_mldsa : ($rm->{'pubkey_ml_dsa'} // '')) : $offered_mldsa;
	# An upgraded row has no pinned ML-DSA-65 key yet, so the offered one has to
	# name its own kind (a valid ML-DSA-65 SPKI) before openssl is asked to
	# verify anything; the hybrid check below then requires both halves.
	return 0 if $upgrade_hybrid && (!length $mldsa || (&peer_key_kind($mldsa) || '') ne 'ml-dsa-65');
	my $keys = &peer_key_map($pubkey, $mldsa);
	if ($row->{'hybrid'}) {
		foreach my $half ( @{ $row->{'components'} || [] } ) {
			return 0 unless $keys->{$half};
		}
	}
	my $stamp = $rm->{'signatorial'} . ':' . $nonce;
	# Claim the nonce before verifying. INSERT OR IGNORE on cache.uuid is one
	# atomic step, so two workers handling a captured request cannot both pass.
	my $claim = &db_query('insert or ignore into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)', $stamp, 'peer_nonce', '__president', &rightNow(), &rightNow());
	return 0 unless $claim && $claim->rows;
	my $canonical = $peer_canonical_path->($c->req->url);
	my $msg = &peer_sign_message($c->req->method, $canonical, $ts, $nonce, $body_sha, $audience);
	my $ok = $row->{'hybrid'}
		? &peer_verify_hybrid($row, $keys, $sig, $msg)
		: &peer_verify_signature($pubkey, $sig, $msg);
	unless ($ok) {
		# A peer still signing the raw reconstructed path_query verifies
		# until it updates; the canonical form above is what new peers sign.
		my $legacy = $c->req->url->path_query;
		if ($legacy ne $canonical) {
			my $legacy_msg = &peer_sign_message($c->req->method, $legacy, $ts, $nonce, $body_sha, $audience);
			$ok = $row->{'hybrid'}
				? &peer_verify_hybrid($row, $keys, $sig, $legacy_msg)
				: &peer_verify_signature($pubkey, $sig, $legacy_msg);
		}
	}
	unless ($ok) {
		# a failed verification releases the claim; a replay is still one insert
		&db_query('delete from cache where context = ? and uuid = ?', 'peer_nonce', $stamp);
		return 0;
	}
	# the claim row is the spent nonce; the first verified contact pins the key,
	# and a verified hybrid offer from a row pinned Ed25519-only upgrades that
	# row with the ML-DSA-65 half (the pinned Ed25519 key stays pubkey)
	unless ($stored) {
		my %pin = ( pubkey => $pubkey, pubkey_kind => $kind );
		$pin{'pubkey_ml_dsa'} = $mldsa if length $mldsa && $row->{'hybrid'};
		$pin_store->(\%pin);
	}
	elsif ($upgrade_hybrid) {
		$pin_store->({ pubkey_kind => $kind, pubkey_ml_dsa => $mldsa });
	}
	$c->stash('peer_verified_key' => $row_key) if $row_key;
	return 1;
}

# Find the row a caller names, whether it is a direct roster row or a machine a
# trusted peer's hub listed in its `mirrors` blob. A machine that is not the hub
# only learns the other peers that way (the Laptop is a mirror on Dev, not a
# direct row), and the hub hands the list over the signed peer rail, so a
# signature from the key it published proves the same caller a direct row would.
# A mirror without a key is not proof and is refused: peer_verify's unsigned
# first contact is for a direct row we chose to enrol, not for a name we only
# heard about. A direct row wins, but takes a missing key from the hub's copy.
sub peer_roster_row_in {
	my ($signatorial, $rows) = @_;
	return undef unless defined $signatorial && length $signatorial;
	$rows = [] unless ref($rows) && reftype($rows) eq 'ARRAY';
	my ($direct, @mirrors);
	for my $rm ( @{$rows} ) {
		next unless ref $rm eq 'HASH';
		$direct = $rm if ($rm->{'signatorial'} || '') eq $signatorial;
		next unless $rm->{'mirrors'};
		my $list = eval { decode_json $rm->{'mirrors'} } || [];
		next unless ref $list eq 'ARRAY';
		for my $mirror ( @{$list} ) {
			next unless ref $mirror eq 'HASH';
			push @mirrors, $mirror if ($mirror->{'signatorial'} || '') eq $signatorial;
		}
	}
	if ($direct) {
		# A restore or an older sync can leave the row without its key; the hub's
		# copy still carries it, and the signature is what decides anyway.
		if (!length($direct->{'pubkey'} || '')) {
			for my $mirror (@mirrors) {
				next unless length($mirror->{'pubkey'} || '');
				$direct->{'pubkey'} = $mirror->{'pubkey'};
				last;
			}
		}
		return $direct;
	}
	for my $mirror (@mirrors) {
		return $mirror if length($mirror->{'pubkey'} || '');
	}
	return undef;
}

sub peer_roster_row {
	my ($signatorial) = @_;
	return undef unless defined $signatorial && length $signatorial;
	my $rows = eval { &db_select('remote_machines')->hashes } || [];
	return &peer_roster_row_in($signatorial, $rows);
}

# Place a connection address on the roster: the direct row, or a machine the
# hub listed in another row's `mirrors` blob, that pins it. This is the roster
# evidence the peer gate already trusts (a pinned key, direct or inherited from
# the hub's copy), applied to an address instead of a signatorial. A relay that
# arrives without its signature - a stale relay cookie, an app poll, a tunnel
# that dropped the headers - is still the house's own machine, and must not read
# as a stranger at the door. It proves nothing and grants nothing: the Dingaling
# is only an alert, and auth stays with peer_verify/peer_allows.
#
# A row pins its best route (ip), its tailnet address, its advertised name
# (fqdn/manager_file), the host of its manager URL, and every interface in its
# handshake blob. An IPv4-mapped IPv6 address (::ffff:1.2.3.4) is the same
# machine as 1.2.3.4. A row with no pinned key proves nothing unless a mirror
# copy carries the key a restore or an older sync left off the row - the same
# inheritance peer_roster_row_in already does for a signatorial.
sub peer_machine_for_address {
	my ($address) = @_;
	my $norm = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^::ffff://i;
		return lc $v;
	};
	my $want = $norm->($address);
	return undef unless length $want;
	my $rows = eval { &db_select('remote_machines')->hashes } || [];
	# db_select's ->hashes is a Mojo collection, not a bare arrayref: ref() names
	# the class, so ref-eq-ARRAY here made the by-address placement dead. The
	# reftype check peer_roster_row_in uses accepts either shape.
	return undef unless ref($rows) && reftype($rows) eq 'ARRAY';
	# The hub's mirror copies are candidates in their own right, and they also
	# carry the key a direct row can lose.
	my (@candidates, %mirror_key);
	foreach my $rm ( @{$rows} ) {
		next unless ref $rm eq 'HASH';
		push @candidates, $rm;
		next unless $rm->{'mirrors'};
		my $list = eval { decode_json $rm->{'mirrors'} } || [];
		next unless ref $list eq 'ARRAY';
		foreach my $mirror ( @{$list} ) {
			next unless ref $mirror eq 'HASH';
			my $sig = $mirror->{'signatorial'} || '';
			$mirror_key{$sig} = $mirror->{'pubkey'}
				if length($sig) && length($mirror->{'pubkey'} || '');
			push @candidates, $mirror;
		}
	}
	my $forms = sub {
		my $rm = shift;
		my @out = ( $rm->{'ip'}, $rm->{'tailnet_ip'}, $rm->{'fqdn'}, $rm->{'manager_file'} );
		foreach my $url ( $rm->{'manager'}, $rm->{'tailnet_manager'} ) {
			next unless defined $url && length $url;
			push @out, $1 if $url =~ m{^[a-z][a-z0-9+.\-]*://([^/:]+)}i;
		}
		if ($rm->{'network'}) {
			my $nets = eval { decode_json $rm->{'network'} } || {};
			if (ref $nets eq 'HASH') {
				foreach my $nic ( values %{$nets} ) {
					next unless ref $nic eq 'HASH';
					push @out, $nic->{'ip'}, $nic->{'ip6'};
				}
			}
		}
		return map { $norm->($_) } grep { defined $_ && length $_ } @out;
	};
	foreach my $rm ( @candidates ) {
		my $key = $rm->{'pubkey'} || '';
		$key = $mirror_key{ $rm->{'signatorial'} || '' } || '' unless length $key;
		next unless length $key;
		foreach my $form ( $forms->($rm) ) {
			return $rm if length($form) && $form eq $want;
		}
	}
	return undef;
}

# A login must prove the name it claims. peer_verify's unsigned path exists for
# a keyless row's first contact; a session that names a machine already on the
# roster is never allowed to use it.
sub peer_verify_strict {
	my ($c, $rm) = @_;
	return 0 unless $c && $rm;
	return 0 unless $c->req->headers->header('X-Peer-Signature');
	return &peer_verify($c, $rm) ? 1 : 0;
}

# --- the house crest (People) ------------------------------------------------
# A crest is the house's face: one hand-drawn picture that people recognise. The
# picture is not the proof. A house key signs a record that names the drawing's
# hashes, and the short fingerprint on that record is what another house compares.
# Everything here is pure or settings-backed; nothing writes the live roster.
sub crest_canonical_json {
	my ($record) = @_;
	return undef unless ref $record eq 'HASH';
	my $copy = { %$record };
	delete $copy->{'sig'};
	delete $copy->{'sig_mldsa'};
	return JSON::PP->new->canonical(1)->encode($copy);
}

sub crest_fingerprint {
	my ($pub) = @_;
	return undef unless defined $pub && length $pub;
	my $hex = uc(&sha256_hex($pub));
	$hex =~ s/(.{4})(?=.)/$1 /g;
	return $hex;
}

# A Crest key is the old 32-byte Ed25519 seed or a hybrid blob
# "CK2:<b64 ed25519 seed>:<b64 ML-DSA-65 private PEM>:<b64 ML-DSA-65 SPKI DER>"
# (or CK3 with the higher-margin ML-DSA-87 half, slice 7). crest_key_ok() is the
# one test every reader uses; the SPKI length and prefix come from the registry.
sub crest_key_ok {
	my ($priv) = @_;
	return 0 unless defined $priv && length $priv;
	return 1 if length($priv) == 32;
	return 0 unless $priv =~ /^(CK2|CK3):([A-Za-z0-9+\/=]+):([A-Za-z0-9+\/=]+):([A-Za-z0-9+\/=]+)\z/;
	my $md_row = &crypto_profile_row('crest_signature', $1 eq 'CK3' ? 'ml-dsa-87' : 'ml-dsa-65');
	my $ed = eval { decode_base64($2) };
	my $pem = eval { decode_base64($3) };
	my $der = eval { decode_base64($4) };
	my $priv_hdr = '-----BEGIN ' . 'PRIVATE KEY-----';
	return 0 unless defined $ed && length($ed) == 32;
	return 0 unless defined $pem && length($pem) && length($pem) < 10000 && index($pem, $priv_hdr) >= 0;
	return 0 unless $md_row && defined $der && length($der) == ($md_row->{'spki_len'} // 0);
	my $prefix = pack('H*', $md_row->{'spki_prefix'} // '');
	return 0 unless length($prefix) && substr($der, 0, length $prefix) eq $prefix;
	return 1;
}

# The registry row of the ML-DSA half a hybrid key blob carries: CK3 is the
# higher-margin ML-DSA-87 root-level key, CK2 the ML-DSA-65 one; a bare Ed25519
# seed has none.
sub crest_key_mldsa_row {
	my ($priv) = @_;
	return undef unless defined $priv;
	return &crypto_profile_row('crest_signature', 'ml-dsa-87') if $priv =~ /^CK3:/;
	return &crypto_profile_row('crest_signature', 'ml-dsa-65') if $priv =~ /^CK2:/;
	return undef;
}

sub crest_private_ed {
	my ($priv) = @_;
	return undef unless defined $priv;
	return $priv if length($priv) == 32;
	return undef unless $priv =~ /^CK[23]:([A-Za-z0-9+\/=]+):/;
	my $ed = eval { decode_base64($1) };
	return (defined $ed && length($ed) == 32) ? $ed : undef;
}

sub crest_private_mldsa {
	my ($priv) = @_;
	return undef unless defined $priv && $priv =~ /^CK[23]:[A-Za-z0-9+\/=]+:([A-Za-z0-9+\/=]+):/;
	my $pem = eval { decode_base64($1) };
	return (defined $pem && length $pem) ? $pem : undef;
}

sub crest_mldsa_public_der {
	my ($priv) = @_;
	return undef unless defined $priv && $priv =~ /^CK[23]:[A-Za-z0-9+\/=]+:[A-Za-z0-9+\/=]+:([A-Za-z0-9+\/=]+)\z/;
	my $der = eval { decode_base64($1) };
	my $md_row = &crest_key_mldsa_row($priv);
	return (defined $md_row && defined $der && length($der) == ($md_row->{'spki_len'} // 0)) ? $der : undef;
}

# ML-DSA-65 sign through the openssl CLI (list form, no shell); the private key
# and message travel as temp files.
sub crest_mldsa_sign {
	my ($pem, $msg) = @_;
	return undef unless defined $pem && length $pem && defined $msg;
	require File::Temp;
	require File::Slurp;
	my $dir = File::Temp::tempdir('jawnos-crest-sign-XXXXXXXX', TMPDIR => 1, CLEANUP => 1);
	my ($kfh, $key) = File::Temp::tempfile('key_XXXXXXXX', DIR => $dir, UNLINK => 0);
	binmode $kfh;
	print $kfh $pem;
	close $kfh;
	my $msg_file = "$dir/msg";
	my $sig_file = "$dir/sig";
	File::Slurp::write_file($msg_file, $msg);
	my $ok = system('openssl', 'pkeyutl', '-sign', '-inkey', $key, '-rawin', '-in', $msg_file, '-out', $sig_file) == 0;
	my $sig = ($ok && -s $sig_file) ? File::Slurp::read_file($sig_file) : '';
	unlink $key, $msg_file, $sig_file;
	return length($sig) ? $sig : undef;
}

sub crest_mldsa_verify {
	my ($der, $sig, $msg) = @_;
	return 0 unless defined $der && length $der && defined $sig && length $sig && defined $msg;
	require File::Temp;
	require File::Slurp;
	my $dir = File::Temp::tempdir('jawnos-crest-verify-XXXXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $key_file = "$dir/pub.der";
	my $msg_file = "$dir/msg";
	my $sig_file = "$dir/sig";
	File::Slurp::write_file($key_file, $der);
	File::Slurp::write_file($msg_file, $msg);
	File::Slurp::write_file($sig_file, $sig);
	my $ok = system('openssl', 'pkeyutl', '-verify', '-pubin', '-keyform', 'DER', '-inkey', $key_file, '-rawin', '-in', $msg_file, '-sigfile', $sig_file) == 0;
	unlink $key_file, $msg_file, $sig_file;
	return $ok ? 1 : 0;
}

our $crest_key_mint_tag = 'ed25519';

# A new Crest key takes the highest-margin current hybrid row: CK3 carries the
# Ed25519 seed (the public half stays the 32-byte key old code reads) plus an
# ML-DSA-87 key pair minted by openssl (slice 7, CNSA 2.0 margin for long-lived
# records); CK2 (ML-DSA-65) is the fallback and a box without either openssl
# ML-DSA algorithm falls back to the bare Ed25519 key. The chosen tag is left in
# $crest_key_mint_tag and warned so a degraded box is visible.
sub crest_key_generate {
	require Crypt::PK::Ed25519;
	my $key = Crypt::PK::Ed25519->new->generate_key;
	my $pub = $key->export_key_raw('public');
	my $ed  = $key->export_key_raw('private');
	$crest_key_mint_tag = 'ed25519';
	for my $spec ( [ 'ml-dsa-87', 'ed25519+ml-dsa-87', 'CK3' ], [ 'ml-dsa-65', 'ed25519+ml-dsa-65', 'CK2' ] ) {
		my ($md_id, $hy_id, $tag) = @{$spec};
		my $md_row = &crypto_profile_row('crest_signature', $md_id);
		my $hy_row = &crypto_profile_row('crest_signature', $hy_id);
		next unless $hy_row && $md_row && ($hy_row->{'status'} // '') eq 'current'
			&& ($md_row->{'status'} // '') eq 'current'
			&& ($md_row->{'openssl_alg'} // '') =~ /^[A-Z0-9-]+$/;
		require File::Temp;
		require File::Slurp;
		my $dir = File::Temp::tempdir('jawnos-crest-key-XXXXXXXX', TMPDIR => 1, CLEANUP => 1);
		my $priv_file = "$dir/mldsa.key";
		my $pub_file = "$dir/mldsa.der";
		if (system('openssl', 'genpkey', '-algorithm', $md_row->{'openssl_alg'}, '-out', $priv_file) == 0
			&& system('openssl', 'pkey', '-in', $priv_file, '-pubout', '-outform', 'DER', '-out', $pub_file) == 0) {
			chmod 0600, $priv_file;
			my $pem = File::Slurp::read_file($priv_file);
			my $der = File::Slurp::read_file($pub_file);
			unlink $priv_file, $pub_file;
			my $prefix = pack('H*', $md_row->{'spki_prefix'} // '');
			if (defined $pem && length $pem && defined $der
				&& length($der) == ($md_row->{'spki_len'} // 0)
				&& length($prefix) && substr($der, 0, length $prefix) eq $prefix) {
				$crest_key_mint_tag = $tag;
				warn "jawnos: crest key minted as $tag ($md_id)\n";
				return ($pub, $tag . ':' . encode_base64($ed, '') . ':' . encode_base64($pem, '') . ':' . encode_base64($der, ''));
			}
		}
	}
	warn "jawnos: crest key minted as ed25519 (no ML-DSA in this openssl build)\n";
	return ($pub, $ed);
}

sub crest_public_from_private {
	my ($priv) = @_;
	my $ed = &crest_private_ed($priv);
	return undef unless defined $ed && length $ed == 32;
	require Crypt::PK::Ed25519;
	my $key = Crypt::PK::Ed25519->new;
	$key->import_key_raw($ed, 'private');
	return $key->export_key_raw('public');
}

# Sign a Crest record. A hybrid key signs both halves: alg and pubkey_mldsa are
# covered by both signatures, sig is the Ed25519 signature and sig_mldsa the
# ML-DSA one (ML-DSA-87 for a new CK3 key, ML-DSA-65 for an older CK2 key). A
# bare Ed25519 key signs as before with alg ed25519.
sub crest_sign_record {
	my ($record, $priv) = @_;
	return undef unless ref $record eq 'HASH' && &crest_key_ok($priv);
	my $ed = &crest_private_ed($priv);
	my $mldsa = &crest_private_mldsa($priv);
	my $md_row = defined $mldsa ? &crest_key_mldsa_row($priv) : undef;
	my $alg = defined $md_row ? 'ed25519+' . $md_row->{'id'} : 'ed25519';
	my $row = &crypto_profile_row('crest_signature', $alg);
	return undef unless $row;
	my $status = $row->{'status'} // '';
	return undef unless $status eq 'current' || $status eq 'fallback';
	my %out = %$record;
	$out{'alg'} = $alg;
	if (defined $mldsa) {
		my $der = &crest_mldsa_public_der($priv);
		return undef unless defined $der;
		$out{'pubkey_mldsa'} = encode_base64($der, '');
	}
	my $json = &crest_canonical_json(\%out);
	return undef unless defined $json;
	require Crypt::PK::Ed25519;
	my $key = Crypt::PK::Ed25519->new;
	$key->import_key_raw($ed, 'private');
	my $sig = $key->sign_message($json);
	return undef unless defined $sig && length $sig == 64;
	$out{'sig'} = encode_base64($sig, '');
	if (defined $mldsa) {
		my $md_sig = &crest_mldsa_sign($mldsa, $json);
		return undef unless defined $md_sig && length($md_sig) == ($md_row->{'sig_len'} // 3309);
		$out{'sig_mldsa'} = encode_base64($md_sig, '');
	}
	return \%out;
}

# Verify a Crest record by its alg (absent = 'ed25519' for records written before
# the field). A hybrid record needs both halves; a retired or unknown alg is
# refused. The outcome is cached for a short window (60 s, 256 entries), keyed by
# the canonical JSON plus both signatures, because a CK3/hybrid check forks
# openssl (ML-DSA-87 is heavier than ML-DSA-65) and the same record is verified
# repeatedly (crest cards, the Accounting loop, pasted CREST1 codes). The
# registry's read-permission check runs before the cache, so retiring a row still
# refuses at once. The public routes that call this are per-source rate limited
# through crest_verify_rate_ok (Freja II review of S7, job 00001397).
our %crest_verify_cache;
our $crest_verify_cache_ttl = 60;
our $crest_verify_cache_max = 256;

sub crest_verify_record {
	my ($record) = @_;
	return 0 unless ref $record eq 'HASH';
	my $alg = $record->{'alg'} // 'ed25519';
	my $row = &crypto_profile_row('crest_signature', $alg);
	return 0 unless $row && &crypto_profile_allows($row, 'read');
	my $json = &crest_canonical_json($record);
	return 0 unless defined $json;
	my $ckey = &sha256_hex(join("\0", $alg, $json, $record->{'sig'} // '', $record->{'sig_mldsa'} // ''));
	my $now = time;
	if (my $hit = $crest_verify_cache{$ckey}) {
		return $hit->{'ok'} ? 1 : 0 if $now - ($hit->{'at'} // 0) < $crest_verify_cache_ttl;
		delete $crest_verify_cache{$ckey};
	}
	my $ok = 0;
	my $sig = eval { decode_base64($record->{'sig'} || '') };
	my $pub = eval { decode_base64($record->{'pubkey'} || '') };
	if ($row->{'hybrid'}) {
		my %parts;
		if (defined $pub && length($pub) == 32 && defined $sig && length($sig) == 64) {
			require Crypt::PK::Ed25519;
			my $key = Crypt::PK::Ed25519->new;
			if (eval { $key->import_key_raw($pub, 'public') }) {
				$parts{'ed25519'} = $key->verify_message($sig, $json) ? 1 : 0;
			}
		}
		my ($md_id) = grep { ($_ // '') =~ /^ml-dsa-/ } @{ $row->{'components'} || [] };
		my $md_row = defined $md_id ? &crypto_profile_row('crest_signature', $md_id) : undef;
		my $der = eval { decode_base64($record->{'pubkey_mldsa'} || '') };
		my $msig = eval { decode_base64($record->{'sig_mldsa'} || '') };
		# Bound both ML-DSA halves before any temp-file write or openssl call:
		# the DER is exactly the row's spki_len bytes carrying its SPKI prefix
		# and the signature exactly its sig_len (2614/4627 for ML-DSA-87, 1974/3309
		# for ML-DSA-65). Anything else is refused here rather than handed to openssl.
		if ($md_row && defined $der && defined $msig
			&& length($der) == ($md_row->{'spki_len'} // 0)
			&& length($msig) == ($md_row->{'sig_len'} // 0)) {
			my $prefix = pack('H*', $md_row->{'spki_prefix'} // '');
			$parts{$md_id} = &crest_mldsa_verify($der, $msig, $json)
				if length($prefix) && substr($der, 0, length $prefix) eq $prefix;
		}
		$ok = &crypto_profile_hybrid_ok($row, \%parts) ? 1 : 0;
	}
	elsif (($row->{'family'} // '') eq 'lattice' && ($row->{'id'} // '') =~ /^ml-dsa-\d+$/) {
		# A pure ML-DSA row: only a non-hybrid lattice row named ml-dsa-<bits>
		# takes this branch (Freja II nit), so a future row cannot ride it by id.
		my $der = eval { decode_base64($record->{'pubkey_mldsa'} || '') };
		my $msig = eval { decode_base64($record->{'sig_mldsa'} || '') };
		if (defined $der && defined $msig
			&& length($der) == ($row->{'spki_len'} // 0)
			&& length($msig) == ($row->{'sig_len'} // 0)) {
			my $prefix = pack('H*', $row->{'spki_prefix'} // '');
			$ok = &crest_mldsa_verify($der, $msig, $json) ? 1 : 0
				if length($prefix) && substr($der, 0, length $prefix) eq $prefix;
		}
	}
	elsif (defined $pub && length $pub == 32 && defined $sig && length $sig == 64) {
		require Crypt::PK::Ed25519;
		my $key = Crypt::PK::Ed25519->new;
		if (eval { $key->import_key_raw($pub, 'public') }) {
			$ok = $key->verify_message($sig, $json) ? 1 : 0;
		}
	}
	# Store and keep the map bounded: drop the oldest entries when over the cap.
	if (keys %crest_verify_cache >= $crest_verify_cache_max) {
		my @old = sort { ($crest_verify_cache{$a}{'at'} // 0) <=> ($crest_verify_cache{$b}{'at'} // 0) } keys %crest_verify_cache;
		my $drop = @old - $crest_verify_cache_max + 1;
		delete @crest_verify_cache{ @old[0 .. $drop - 1] } if $drop > 0;
	}
	$crest_verify_cache{$ckey} = { ok => $ok ? 1 : 0, at => $now };
	return $ok ? 1 : 0;
}

# Per-source rate limit for the public routes that call crest_verify_record
# (Freja II review of S7): each distinct record can cost an openssl process
# spawn (ML-DSA-87 is heavier than ML-DSA-65), so a bot trying many CREST1 codes
# from one address is capped per window; the verify outcome itself is cached by
# crest_verify_record. Fails open when the store is unavailable so a public door
# keeps answering.
sub crest_verify_rate_ok {
	my ($c, $what, $limit, $window) = @_;
	$what = 'crest' unless defined $what && length $what;
	$limit = 30 unless defined $limit && $limit > 0;
	$window = 600 unless defined $window && $window > 0;
	my $caller = eval { $c && ref $c && $c->can('tx') ? ($c->tx->remote_address // '') : '' } // '';
	$caller = 'unknown' unless length $caller;
	my $context = 'crest_verify_' . $what;
	my $over = 0;
	my $ok = eval {
		my $now_ms = &rightNow();
		# Name every column of idx1_cache (app, device, context, subcontext) so the
		# check is an index seek rather than a scan of the whole cache table; the
		# caller address rides in `subcontext` only, `device` stays the constant
		# `crest` scope (Freja II notes on jobs 00001397 and 00001448).
		my $recent = &db_query(
			'select count(*) as c from cache where app = ? and device = ? and context = ? and subcontext = ? and server_time > ?',
			'__president', 'crest', $context, $caller, $now_ms - $window * 1000
		)->hashes->[0];
		if ($recent && ($recent->{'c'} || 0) >= $limit) {
			$over = 1;
		}
		else {
			&db_query('delete from cache where app = ? and device = ? and context = ? and subcontext = ? and server_time < ?',
				'__president', 'crest', $context, $caller, $now_ms - $window * 1000);
			&db_insert('cache', {
				uuid => &random_string_creator(18),
				app => '__president',
				device => 'crest',
				context => $context,
				subcontext => $caller,
				server_time => $now_ms,
				timestamp => $now_ms,
			});
		}
		1;
	};
	return 1 unless $ok;
	return $over ? 0 : 1;
}

sub crest_record_read {
	my $raw = &setting_grabber({ app => '__president', setting => 'crest', device => 'all' });
	return {} unless defined $raw && length $raw;
	my $record = eval { decode_json($raw) };
	return ref $record eq 'HASH' ? $record : {};
}

sub crest_record_write {
	my ($record) = @_;
	return 0 unless ref $record eq 'HASH';
	&setting_setter({ app => '__president', setting => 'crest', device => 'all', value => encode_json($record) });
	return 1;
}

sub crest_key_read {
	my ($suds) = @_;
	return undef unless defined $suds && length $suds;
	my $sealed = &setting_grabber({ app => '__president', setting => 'crest_key', device => 'all' });
	return undef unless defined $sealed && length $sealed;
	my $plain = &note_decrypter($suds, $sealed);
	return undef unless defined $plain && length $plain;
	my $raw = eval { decode_base64($plain) };
	return &crest_key_ok($raw) ? $raw : undef;
}

sub crest_key_write {
	my ($suds, $priv) = @_;
	return 0 unless defined $suds && length $suds && &crest_key_ok($priv);
	my $sealed = &note_encrypter($suds, encode_base64($priv, ''));
	return 0 unless defined $sealed && length $sealed;
	&setting_setter({ app => '__president', setting => 'crest_key', device => 'all', value => $sealed });
	return 1;
}

sub crest_house_name_read {
	my $name = &setting_grabber({ app => '__president', setting => 'house_name', device => 'all' });
	$name = &setting_grabber({ app => 'me', setting => 'my_name' }) unless defined $name && length $name;
	$name = &machine_name() unless defined $name && length $name;
	return (defined $name && length $name) ? $name : 'Home';
}

# The address another house reaches this one at. A configured domain that is
# not loopback wins, since it survives the machine moving between networks;
# otherwise the machine's private LAN address on the manager's working port.
# Empty when it has neither: a crest met in person still identifies a house that
# cannot be called, it just cannot be looked up until its address is known.
sub crest_origin {
	my $config = eval { &config_reader() } || {};
	my $host = $config->{'domain'} || '';
	$host =~ s/^\s+|\s+$//g;
	$host = '' if $host =~ /^(?:127\.|0\.0\.0\.0$|localhost$)/i;
	unless (length $host) {
		foreach my $nic ( @{ &lan_presence_network() || [] } ) {
			next unless ($nic->{'ip'} // '') =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
			$host = $nic->{'ip'};
			last;
		}
	}
	return '' unless length $host;
	my $port = $config->{'working_port'} || $config->{'port'} || 45545;
	return "https://$host:$port";
}

# Where a peer crest says its house can be reached. New codes carry the origin
# in the signed record; a card from before that names the manager endpoint, and
# the origin is that endpoint without /manager.
sub crest_entry_origin {
	my ($entry) = @_;
	return '' unless ref $entry eq 'HASH';
	my $crest = ref $entry->{'crest'} eq 'HASH' ? $entry->{'crest'} : {};
	my $origin = $crest->{'origin'} || '';
	unless (length $origin) {
		my $manager = $entry->{'endpoints'}->{'manager'} || '';
		$origin = $1 if $manager =~ m{^(https?://[^/]+)};
	}
	$origin =~ s{/+$}{};
	return '' unless $origin =~ m{^https?://[A-Za-z0-9.:\[\]-]+$};
	return $origin;
}

# A member machine backs the house crest with its peer key. The house key signs
# the crest itself; a cosignature is the same crest named by a machine, signed
# by the key the rest of the house already pins to it. It is identity only -
# uuid, house key and fingerprint - so a re-scan (a new dhash or version) does
# not require every machine to sign again.
sub crest_member_cosig_statement {
	my ($crest) = @_;
	return undef unless ref $crest eq 'HASH'
		&& length($crest->{'uuid'} || '') && length($crest->{'pubkey'} || '');
	return {
		format => 'jawnos-crest-cosig',
		cosign_version => 1,
		crest_uuid => $crest->{'uuid'},
		crest_pubkey => $crest->{'pubkey'},
		fingerprint => $crest->{'fingerprint'} || '',
		dhash => $crest->{'dhash'} || '',
		signatorial => &signatorial_designer(),
		# The crest's own update time, not the moment of signing: the statement is
		# then the same on every pass, so re-posting it changes no row.
		at => $crest->{'server_time'} || $crest->{'issued'} || &rightNow(),
	};
}

sub crest_member_cosign {
	my ($crest) = @_;
	my $statement = &crest_member_cosig_statement($crest);
	return undef unless $statement;
	my $pub = &peer_pubkey();
	return undef unless $pub && index($pub, '-----BEGIN PUBLIC KEY-----') == 0;
	# The key is part of the signed statement: a verifier rebuilds the JSON from
	# the record it was handed, so every field it checks must have been signed.
	$statement->{'pubkey'} = $pub;
	my $json = JSON::PP->new->canonical(1)->encode($statement);
	my $sig = &peer_sign_blob($json);
	return undef unless length $sig;
	return { %$statement, sig => $sig };
}

sub crest_member_cosig_verify {
	my ($cosig, $pubkey) = @_;
	return 0 unless ref $cosig eq 'HASH';
	return 0 unless ($cosig->{'format'} || '') eq 'jawnos-crest-cosig';
	my $pub = $pubkey || $cosig->{'pubkey'} || '';
	return 0 unless $pub && index($pub, '-----BEGIN PUBLIC KEY-----') == 0;
	my $sig = $cosig->{'sig'} || '';
	return 0 unless length $sig;
	my $copy = { %$cosig };
	delete $copy->{'sig'};
	my $json = JSON::PP->new->canonical(1)->encode($copy);
	return &signature_verify($pub, $json, $sig) ? 1 : 0;
}

sub crest_member_cosig_matches {
	my ($cosig, $crest) = @_;
	return 0 unless ref $cosig eq 'HASH' && ref $crest eq 'HASH';
	return 0 unless ($cosig->{'crest_uuid'} || '') eq ($crest->{'uuid'} || '');
	return 0 unless ($cosig->{'crest_pubkey'} || '') eq ($crest->{'pubkey'} || '');
	my $fingerprint = $crest->{'fingerprint'} || '';
	return 0 if length $fingerprint && ($cosig->{'fingerprint'} || '') ne $fingerprint;
	return 1;
}

# The cosignatures this house can check: a roster row that names the crest, with
# its signature verified against the key pinned on that row. The local machine
# is not in its own roster, so include_local adds a fresh signature of its own.
sub crest_member_cosig_list {
	my ($crest, $opts) = @_;
	$opts ||= {};
	return [] unless ref $crest eq 'HASH' && length($crest->{'uuid'} || '');
	my @out;
	my %seen;
	foreach my $rm ( @{ &db_select('remote_machines')->hashes || [] } ) {
		next unless ($rm->{'crest_uuid'} || '') eq $crest->{'uuid'};
		my $cosig = eval { decode_json($rm->{'crest_cosig'} || '') };
		next unless ref $cosig eq 'HASH';
		next unless &crest_member_cosig_matches($cosig, $crest);
		next unless &crest_member_cosig_verify($cosig, $rm->{'pubkey'});
		next unless ($cosig->{'signatorial'} || '') eq ($rm->{'signatorial'} || '');
		next if $seen{$cosig->{'signatorial'}}++;
		push @out, {
			signatorial => $cosig->{'signatorial'},
			hostname => $rm->{'hostname'} || '',
			at => $cosig->{'at'} || '',
			cosig => $cosig,
		};
	}
	@out = sort { lc($a->{'hostname'} || $a->{'signatorial'}) cmp lc($b->{'hostname'} || $b->{'signatorial'}) } @out;
	if ($opts->{'include_local'}) {
		my $local = &crest_member_cosign($crest);
		unshift @out, {
			signatorial => $local->{'signatorial'},
			hostname => &machine_name(),
			at => $local->{'at'},
			cosig => $local,
		} if $local && !$seen{$local->{'signatorial'}};
	}
	return \@out;
}

# A peer handed this house its cosignature. It must name the crest this house
# holds and verify against the key pinned to that machine; a row with no key
# yet pins the key its signature carries, the same first-contact rule the peer
# rail uses. The statement is kept on the row, so it still verifies after the
# request itself is gone.
sub crest_member_cosig_accept {
	my ($rm, $crest, $cosig) = @_;
	return { ok => 0, error => 'no such machine' } unless ref $rm eq 'HASH' && ($rm->{'uuid'} || '');
	return { ok => 0, error => 'this house holds no crest' } unless ref $crest eq 'HASH' && ($crest->{'uuid'} || '');
	return { ok => 0, error => 'not a crest cosignature' } unless &crest_member_cosig_verify($cosig, $rm->{'pubkey'});
	return { ok => 0, error => 'the cosignature names another crest' } unless &crest_member_cosig_matches($cosig, $crest);
	my $signatorial = $cosig->{'signatorial'} || '';
	return { ok => 0, error => 'the cosignature names another machine' }
		unless length $signatorial && $signatorial eq ($rm->{'signatorial'} || '');
	# A repeated pass re-sends the same statement; keep the row's server_time still.
	my $stored = encode_json($cosig);
	if (($rm->{'crest_uuid'} || '') eq $crest->{'uuid'} && ($rm->{'crest_cosig'} || '') eq $stored) {
		return { ok => 1, signatorial => $signatorial, unchanged => 1 };
	}
	my $update = {
		crest_uuid => $crest->{'uuid'},
		crest_cosig => $stored,
		server_time => &rightNow(),
	};
	$update->{'pubkey'} = $cosig->{'pubkey'} unless ($rm->{'pubkey'} || '');
	&db_update('remote_machines', $update, { uuid => $rm->{'uuid'} });
	return { ok => 1, signatorial => $signatorial };
}

# Tell the other machines which crest this one backs. Each peer verifies the
# signature against the key it already pins for us and records it on our roster
# row. The roster is this machine's own view and does not sync, so every machine
# posts to every peer: each one gathers the backers it has heard from itself.
sub crest_member_cosig_sync {
	my $crest = &crest_record_read();
	return 0 unless $crest->{'uuid'} && $crest->{'pubkey'};
	my $cosig = &crest_member_cosign($crest);
	return 0 unless $cosig;
	my $me = &signatorial_designer();
	my $sent = 0;
	foreach my $rm ( @{ &db_select('remote_machines')->hashes || [] } ) {
		my $rsig = $rm->{'signatorial'};
		next unless $rsig && $rsig ne $me;
		my ($ua, $p) = &peer_useragent($rm);
		next unless $ua && ref $p eq 'HASH' && $p->{'manager'};
		my $res = eval { $ua->inactivity_timeout(15)->post(
			$p->{'manager'} . '/manager/crest/cosign?signatorial=' . $me
			=> json => { crest_uuid => $crest->{'uuid'}, cosig => $cosig }
		)->result };
		$sent++ if $res && $res->is_success;
	}
	return $sent;
}

sub crest_sha256_file {
	my ($file) = @_;
	return undef unless $file && -e $file;
	my $bytes = read_file($file);
	return (defined $bytes && length $bytes) ? &sha256_hex($bytes) : undef;
}

# Normalize the drawing the same way every time: grayscale, level, deskew when
# the paper allows it, trim to the ink, and cap the long side. The color original
# is kept separately for the person to look at; this is the matching reference.
sub crest_normalize_image {
	my ($src, $dst) = @_;
	return 0 unless $src && $dst && -e $src;
	# The bridge normalizes without deskew, which matches the fallback magick
	# command below (the one magick already falls back to when deskew fails).
	return 1 if &image_bridge_normalize($src, $dst, 1024);
	my @cmd = ('magick', $src, '-colorspace', 'Gray', '-normalize',
		'-deskew', '40%', '-trim', '+repage', '-resize', '1024x1024>', $dst);
	my $rc = system(@cmd);
	if ($rc != 0 || !-e $dst || -s $dst == 0) {
		@cmd = ('magick', $src, '-colorspace', 'Gray', '-normalize',
			'-trim', '+repage', '-resize', '1024x1024>', $dst);
		$rc = system(@cmd);
	}
	return ($rc == 0 && -e $dst && -s $dst > 0) ? 1 : 0;
}

# A 64-bit difference hash: resize to 9x8, compare each pixel to its right-hand
# neighbour, one bit each. Small enough to store in the record, cheap to compare.
sub crest_dhash {
	my ($file) = @_;
	return undef unless $file && -e $file;
	my $raw = &image_bridge_gray($file, 9, 8);
	if (!defined $raw || length $raw != 72) {
		open(my $fh, '-|', 'magick', $file, '-resize', '9x8!', '-colorspace', 'Gray', '-depth', '8', 'gray:-') or return undef;
		binmode $fh;
		$raw = do { local $/; <$fh> };
		close $fh;
	}
	return undef unless defined $raw && length $raw == 72;
	my $bits = 0;
	my $n = 0;
	for my $y (0..7) {
		for my $x (0..7) {
			my $a = ord(substr($raw, $y * 9 + $x, 1));
			my $b = ord(substr($raw, $y * 9 + $x + 1, 1));
			$bits |= (1 << $n) if $a > $b;
			$n++;
		}
	}
	return sprintf('%016x', $bits);
}

sub crest_hamming {
	my ($a, $b) = @_;
	return undef unless defined $a && defined $b && $a =~ /^[0-9a-f]{16}$/i && $b =~ /^[0-9a-f]{16}$/i;
	my $ba = unpack('B*', pack('H*', $a));
	my $bb = unpack('B*', pack('H*', $b));
	my $n = 0;
	$n++ for grep { substr($ba, $_, 1) ne substr($bb, $_, 1) } 0..63;
	return $n;
}

1;
