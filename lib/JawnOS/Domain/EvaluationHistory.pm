package subs;

# EvaluationHistory: the sealed history of successful Evaluation reports.
#
# A report used to live only as the latest JSON in settings and a machine-local
# cache. That kept no memory: the next run could not tell whether a relationship
# had been seen before, and a link was filed or pruned from one window. This
# module keeps every successful report in evaluation_history, with the report
# body sealed under the house key (JS1:...). The metadata (scope, time, model,
# tokens) stays readable so the history can be listed and pruned without opening
# every body. The latest snapshot stays in its own sealed setting: only the next
# run needs it.
#
# The history is synced like any table carrying server_time. A peer receives the
# sealed body and can open it only with the house key, which is the same rule the
# rest of the house uses for notes and credentials.
#
# `evaluation_history_standing` is the read that makes the history useful to the
# agent: it counts how often each evidence pair appeared in the recent reports,
# so Evaluation.pm can require a relationship to persist before it is filed or
# pruned. `seen` is the number of reports that named the pair, not a count of
# independent observations - the report windows overlap on purpose.
#
# Embedding the reports later is a separate, machine-local index (like the
# Coding agent's code index). The sealed body is the source; the index never
# syncs.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use JSON::PP ();
use Mojo::JSON qw(decode_json encode_json);

our $EVALUATION_HISTORY_KEEP_DAYS = 365;
our $EVALUATION_HISTORY_KEEP_MAX  = 1000;
our $EVALUATION_HISTORY_STANDING_RUNS = 30;
our $EVALUATION_HISTORY_PRUNE_BATCH = 200;
our $EVALUATION_HISTORY_SCHEMA = 1;

my $looks_sealed = sub {
	my ($value) = @_;
	return 0 unless defined $value && length $value;
	return 1 if $value =~ /^(?:JS1:|Salted__)/;
	return 1 if index($value, ':::---:::') >= 0;
	return 0;
};

my $history_key = sub {
	my $key = eval { &subs::suds_grabber() };
	return (defined $key && !ref $key && length $key) ? $key : '';
};

my $history_seal = sub {
	my ($plain) = @_;
	return undef unless defined $plain && length $plain;
	my $key = $history_key->();
	return undef unless length $key;
	# The cipher works on UTF-8 bytes. A legacy settings value can arrive with
	# the UTF8 flag on while the opened result is a byte string; compare the
	# same bytes, not the same Perl scalar.
	my $want = utf8::is_utf8($plain) ? encode_utf8($plain) : $plain;
	my $sealed = eval { &subs::note_encrypter($key, $plain, 1) };
	return undef unless defined $sealed && length $sealed && index($sealed, 'JS1:') == 0;
	# Never hand back a letter that cannot be read again.
	my $back = eval { &subs::note_decrypter($key, $sealed) };
	return undef unless defined $back && $back eq $want;
	return $sealed;
};

my $history_open = sub {
	my ($sealed, $timestamp) = @_;
	return '' unless defined $sealed && length $sealed;
	my $key = $history_key->();
	return '' unless length $key;
	my $plain = eval { &subs::note_decrypter($key, $sealed, $timestamp) };
	return (defined $plain && length $plain) ? $plain : '';
};

my $history_canonical = sub {
	my ($value) = @_;
	return undef unless ref $value;
	return JSON::PP->new->canonical->utf8->encode($value);
};

my $history_headline = sub {
	my ($report) = @_;
	my $pieces = eval { &subs::evaluation_report_pieces($report) };
	if (ref $pieces eq 'HASH' && defined $pieces->{'headline'} && length $pieces->{'headline'}) {
		return $pieces->{'headline'};
	}
	my $text = ($report->{'text'} || '') . '';
	my ($first) = grep { /\S/ } split /\n/, $text;
	$first = '' unless defined $first;
	$first =~ s/^\s+|\s+$//g;
	$first = substr($first, 0, 200);
	return $first;
};

my $history_payload = sub {
	my ($report) = @_;
	return undef unless ref $report eq 'HASH';
	my %copy = %{$report};
	# The snapshot is the next run's comparison, not part of the prose history.
	# Keeping it out of every row is what makes a year of reports affordable.
	delete @copy{qw(snapshot store_error stored)};
	$copy{'schema'} = $EVALUATION_HISTORY_SCHEMA unless defined $copy{'schema'};
	$copy{'headline'} = $history_headline->($report)
		unless defined $copy{'headline'} && length $copy{'headline'};
	return \%copy;
};

my $history_row_payload = sub {
	my ($row) = @_;
	return undef unless ref $row eq 'HASH' && defined $row->{'body'} && length $row->{'body'};
	my $plain = $history_open->($row->{'body'}, $row->{'timestamp'});
	if (length $plain) {
		my $data = eval { decode_json($plain) };
		return $data if ref $data eq 'HASH';
	}
	# A very old row written before the body was sealed is still readable.
	my $plain_legacy = eval { decode_json($row->{'body'}) };
	return $plain_legacy if ref $plain_legacy eq 'HASH';
	return undef;
};

my $snapshot_read = sub {
	my ($app) = @_;
	my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'evaluation_snapshot', device => 'all' }) };
	return undef unless defined $raw && !ref $raw && length $raw;
	my $plain = $raw;
	if ($looks_sealed->($raw)) {
		$plain = $history_open->($raw, undef);
	}
	return undef unless length $plain;
	my $data = eval { decode_json($plain) };
	return undef unless ref $data eq 'HASH';
	return $data->{'snapshot'};
};

my $snapshot_store = sub {
	my ($app, $snapshot) = @_;
	return 0 unless ref $snapshot eq 'HASH' || ref $snapshot eq 'ARRAY';
	my $json = $history_canonical->({ snapshot => $snapshot });
	return 0 unless defined $json;
	my $sealed = $history_seal->($json);
	return 0 unless defined $sealed;
	eval { &subs::setting_setter({ app => $app, setting => 'evaluation_snapshot', value => $sealed, device => 'all' }) };
	return 1;
};

# One legacy settings row, opened if it is already sealed. Used by the backfill
# and by the read fallback. The newest row wins, whatever device class wrote it.
my $legacy_setting_row = sub {
	my ($setting, $app) = @_;
	my $row = eval {
		&subs::db_query(
			'select rowid as rid, value, timestamp from settings where app = ? and setting = ?'
			. ' and value is not null and value != \'\''
			. ' order by cast(coalesce(server_time, timestamp, 0) as integer) desc limit 1',
			$app, $setting
		)->hashes->[0];
	};
	return undef unless ref $row eq 'HASH';
	my $raw = $row->{'value'};
	my $plain = $raw;
	if ($looks_sealed->($raw)) {
		$plain = $history_open->($raw, $row->{'timestamp'});
		return undef unless length $plain;
	}
	# Mojo::JSON wants UTF-8 bytes. A setting read can arrive with the UTF8 flag
	# already on; encode it once here so every legacy decode sees the same bytes.
	$plain = encode_utf8($plain) if utf8::is_utf8($plain);
	return { rid => $row->{'rid'}, raw => $raw, plain => $plain, timestamp => $row->{'timestamp'} };
};

my $history_exists = sub {
	my ($app, $run) = @_;
	return 0 unless defined $run && length $run;
	my $row = eval {
		&subs::db_query('select uuid from evaluation_history where app = ? and run = ? limit 1', $app, $run)->hashes->[0];
	};
	return ($row && $row->{'uuid'}) ? 1 : 0;
};

my $history_insert = sub {
	my ($app, $kind, $timestamp, $run, $payload, $extra) = @_;
	$extra = {} unless ref $extra eq 'HASH';
	my $json = $history_canonical->($payload);
	return undef unless defined $json;
	my $sealed = $history_seal->($json);
	return undef unless defined $sealed;
	my $row = {
		app => $app,
		kind => $kind,
		timestamp => $timestamp,
		run => $run,
		body => $sealed,
		body_hash => sha256_hex($json),
		schema_version => $EVALUATION_HISTORY_SCHEMA,
		%{$extra},
	};
	my $inserted = eval { &subs::db_insert('evaluation_history', $row) };
	return $inserted ? $row : undef;
};

# Store one successful report. Returns { ok, uuid, headline } or { ok => 0,
# error }. A failed run is not a report and is never stored; the run log already
# keeps that record. No key means no write: a report is never left in plaintext.
sub evaluation_report_store {
	my ($app, $report, $opts) = @_;
	$app = '__president' unless defined $app && length $app;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'not a report' } unless ref $report eq 'HASH';
	return { ok => 0, error => 'a failed run is not a report' } if $report->{'error'};
	my $payload = $history_payload->($report);
	return { ok => 0, error => 'the report could not be prepared' } unless $payload;
	my $run = defined $report->{'run'} && length $report->{'run'} ? $report->{'run'} : '';
	return { ok => 1, duplicate => 1 } if length $run && $history_exists->($app, $run);
	my $timestamp = $report->{'timestamp'} || &subs::rightNow();
	my $extra = {
		device => $report->{'machine'} || &subs::device_setter(),
		model => $report->{'model'} || '',
		depth => $report->{'depth'} || '',
		tokens_in => $report->{'tokens_in'} || 0,
		tokens_out => $report->{'tokens_out'} || 0,
	};
	my $row = $history_insert->($app, 'report', $timestamp, $run, $payload, $extra);
	return { ok => 0, error => 'no house key, so the report was not sealed' } unless $row;
	$snapshot_store->($app, $report->{'snapshot'}) if ref $report->{'snapshot'};
	eval { &evaluation_history_prune($app) };
	return { ok => 1, uuid => $row->{'uuid'} || '', headline => $payload->{'headline'} || '' };
}

# The report a scope last produced. The history is the source; a sealed or plain
# legacy setting and the old machine-local cache remain as fallbacks until the
# backfill has run everywhere.
sub evaluation_report_for {
	my ($app) = @_;
	$app = '__president' unless defined $app && length $app;
	my $row = eval {
		&subs::db_query(
			"select * from evaluation_history where app = ? and kind = 'report'"
			. ' order by cast(timestamp as integer) desc limit 1',
			$app
		)->hashes->[0];
	};
	if (ref $row eq 'HASH') {
		my $report = $history_row_payload->($row);
		if (ref $report eq 'HASH') {
			my $snapshot = $snapshot_read->($app);
			$report->{'snapshot'} = $snapshot if ref $snapshot eq 'HASH' || ref $snapshot eq 'ARRAY';
			return $report;
		}
	}
	my $legacy = $legacy_setting_row->('evaluation_report', $app);
	if ($legacy) {
		my $report = eval { decode_json($legacy->{'plain'}) };
		if (ref $report eq 'HASH') {
			return {} if $report->{'error'};
			return $report;
		}
	}
	my $cached = eval { &subs::cache_get({ app => $app, context => 'evaluation_report' }) };
	return $cached if ref $cached eq 'HASH' && %{$cached};
	return {};
}

# The rolling headlines a scope has seen, newest first. A migrated headline is
# its own row; a full report's headline is derived from its stored text.
sub evaluation_headline_list {
	my ($app, $limit) = @_;
	$app = '__president' unless defined $app && length $app;
	$limit = 40 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	my $rows = eval {
		&subs::db_query(
			"select * from evaluation_history where app = ? and kind in ('report','headline')"
			. ' order by cast(timestamp as integer) desc limit ?',
			$app, $limit
		)->hashes;
	} || [];
	my @out;
	foreach my $row ( @{$rows} ) {
		my $payload = $history_row_payload->($row);
		next unless ref $payload eq 'HASH';
		my $headline = $payload->{'headline'} || '';
		$headline = $history_headline->({ text => $payload->{'text'} || '' })
			unless length $headline;
		next unless length $headline;
		push @out, { timestamp => ($row->{'timestamp'} || 0) + 0, headline => $headline };
	}
	return \@out if @out;
	my $legacy = $legacy_setting_row->('evaluation_headlines', $app);
	if ($legacy) {
		my $heads = eval { decode_json($legacy->{'plain'}) };
		return ref $heads eq 'ARRAY' ? $heads : [];
	}
	return [];
}

# Decrypted reports, newest first, for the correlation read and (later) the
# embedding index. The body is opened here and never written back.
sub evaluation_history_reports {
	my ($app, $limit, $since) = @_;
	my $all = defined $app && ($app eq '*' || $app eq '__all__');
	$app = '__president' unless $all || (defined $app && length $app);
	$limit = $EVALUATION_HISTORY_STANDING_RUNS unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	my $sql = "select * from evaluation_history where kind = 'report'";
	my @bind;
	unless ($all) {
		$sql .= ' and app = ?';
		push @bind, $app;
	}
	if (defined $since && $since =~ /^\d+$/ && $since > 0) {
		$sql .= ' and cast(timestamp as integer) >= ?';
		push @bind, $since;
	}
	$sql .= ' order by cast(timestamp as integer) desc limit ?';
	push @bind, $limit;
	my $rows = eval { &subs::db_query($sql, @bind)->hashes } || [];
	my @out;
	foreach my $row ( @{$rows} ) {
		my $report = $history_row_payload->($row);
		next unless ref $report eq 'HASH';
		$report->{'timestamp'} = ($row->{'timestamp'} || 0) + 0;
		$report->{'uuid'} = $row->{'uuid'} || '';
		$report->{'body_hash'} = $row->{'body_hash'} || '';
		$report->{'app'} = $row->{'app'} || $app;
		push @out, $report;
	}
	return \@out;
}

# One report by its row id, for an index hit that must not read the whole
# history. The same sealed body and metadata as the list read.
sub evaluation_history_report_by_uuid {
	my ($uuid) = @_;
	return {} unless defined $uuid && length $uuid;
	my $row = eval {
		&subs::db_query("select * from evaluation_history where uuid = ? and kind = 'report' limit 1", $uuid)->hashes->[0];
	};
	return {} unless ref $row eq 'HASH';
	my $report = $history_row_payload->($row);
	return {} unless ref $report eq 'HASH';
	$report->{'timestamp'} = ($row->{'timestamp'} || 0) + 0;
	$report->{'uuid'} = $row->{'uuid'} || '';
	$report->{'body_hash'} = $row->{'body_hash'} || '';
	$report->{'app'} = $row->{'app'} || '';
	return $report;
}

# The merge contract is the content, not the peer's row id: two machines that
# migrated the same legacy report can hold it under different uuids. A sync row
# that matches an existing app/kind/time/body hash is already merged.
sub evaluation_history_content_exists {
	my ($row) = @_;
	return 0 unless ref $row eq 'HASH';
	my $hash = $row->{'body_hash'} // '';
	return 0 unless length $hash;
	my $hit = eval {
		&subs::db_select('evaluation_history', ['uuid'], {
			app => $row->{'app'} // '',
			kind => $row->{'kind'} // '',
			timestamp => $row->{'timestamp'} // '',
			body_hash => $hash,
		})->hashes->[0];
	};
	return $hit ? 1 : 0;
}

sub evaluation_history_evidence {
	my ($app, $limit) = @_;
	my $reports = &evaluation_history_reports($app, $limit);
	return [ map { ref $_->{'evidence'} eq 'HASH' ? $_->{'evidence'} : {} } @{$reports} ];
}

my $standing_clears = sub {
	my ($kind, $entry) = @_;
	return 0 unless ref $entry eq 'HASH';
	if ($kind eq 'related') {
		my $c = $entry->{'correlation'};
		return 0 unless ref $c eq 'HASH' && defined $c->{'r'};
		return abs($c->{'r'}) >= 0.5 ? 1 : 0;
	}
	if ($kind eq 'around') {
		return (($entry->{'lift'} || 0) >= 1.5 && ($entry->{'hits'} || 0) >= 4) ? 1 : 0;
	}
	if ($kind eq 'conditions') {
		return (defined $entry->{'z'} && abs($entry->{'z'}) >= 1.5 && ($entry->{'n'} || 0) >= 4) ? 1 : 0;
	}
	if ($kind eq 'different') {
		return (defined $entry->{'z'} && abs($entry->{'z'}) >= 0.8) ? 1 : 0;
	}
	return 0;
};

# How often each evidence pair appeared in the recent reports. `seen` counts
# reports, `of` is the number of reports read; the windows overlap, so this is a
# persistence signal, not an independent sample count. Sorted strongest first.
sub evaluation_history_standing {
	my ($app, $opts) = @_;
	$app = '__president' unless defined $app && length $app;
	$opts = {} unless ref $opts eq 'HASH';
	my $runs = $opts->{'runs'} || $EVALUATION_HISTORY_STANDING_RUNS;
	my $reports = &evaluation_history_reports($app, $runs);
	my %stand;
	foreach my $report ( @{$reports} ) {
		my $evidence = $report->{'evidence'};
		next unless ref $evidence eq 'HASH';
		my $at = ($report->{'timestamp'} || 0) + 0;
		foreach my $kind ( qw(related around conditions different) ) {
			my $list = $evidence->{$kind};
			next unless ref $list eq 'ARRAY';
			foreach my $entry ( @{$list} ) {
				next unless ref $entry eq 'HASH';
				my $other = $entry->{'app'} || $entry->{'vs_app'} || '';
				next unless length $other;
				next unless $standing_clears->($kind, $entry);
				my $measure = $entry->{'measure'} || '';
				my $key = join "\t", $kind, $other, $measure;
				my $s = $stand{$key} ||= {
					kind => $kind, app => $other, measure => $measure,
					seen => 0, first_seen => $at, last_seen => 0, current => $entry,
				};
				$s->{'seen'}++;
				$s->{'first_seen'} = $at if !$s->{'first_seen'} || $at < $s->{'first_seen'};
				$s->{'last_seen'} = $at if $at > $s->{'last_seen'};
				$s->{'current'} = $entry;
			}
		}
	}
	my $of = scalar @{$reports};
	foreach my $s ( values %stand ) { $s->{'of'} = $of; }
	return [ sort { ($b->{'seen'} || 0) <=> ($a->{'seen'} || 0)
		|| ($b->{'last_seen'} || 0) <=> ($a->{'last_seen'} || 0) } values %stand ];
}

# Keep a year and a bounded row count per scope. One batch of old rows and one
# batch beyond the count run after each report; a machine that stops evaluating
# keeps its last rows, which is what the read wants anyway.
sub evaluation_history_prune {
	my ($app, $keep_days, $keep_max) = @_;
	$app = '__president' unless defined $app && length $app;
	$keep_days = $EVALUATION_HISTORY_KEEP_DAYS unless defined $keep_days && $keep_days =~ /^\d+$/;
	$keep_max = $EVALUATION_HISTORY_KEEP_MAX unless defined $keep_max && $keep_max =~ /^\d+$/;
	my $cutoff = &subs::rightNow() - $keep_days * 86400000;
	my $removed = 0;
	my $old = eval {
		&subs::db_query(
			'select rowid from evaluation_history where app = ? and cast(timestamp as integer) < ?'
			. ' order by cast(timestamp as integer) limit ?',
			$app, $cutoff, $EVALUATION_HISTORY_PRUNE_BATCH
		)->hashes;
	} || [];
	foreach my $row ( @{$old} ) {
		&subs::db_delete('evaluation_history', { rowid => $row->{'rowid'} });
		$removed++;
	}
	my $extra = eval {
		&subs::db_query(
			'select rowid from evaluation_history where app = ?'
			. ' order by cast(timestamp as integer) desc limit -1 offset ?',
			$app, $keep_max
		)->hashes;
	} || [];
	foreach my $row ( @{$extra} ) {
		&subs::db_delete('evaluation_history', { rowid => $row->{'rowid'} });
		$removed++;
	}
	return $removed;
}

# Bring one scope's legacy report and headlines into the sealed history, and
# seal the legacy settings in place. Idempotent: a rerun skips rows already
# keyed by their legacy run id and leaves an already-sealed setting alone.
# The settings are not deleted: a peer may sync the deletion before it receives
# the history row, and a sealed fallback costs one row per scope.
sub evaluation_history_migrate {
	my ($app) = @_;
	$app = '__president' unless defined $app && length $app;
	my $key = $history_key->();
	return { ok => 0, error => 'no house key' } unless length $key;
	my $has = eval { &subs::db_query("select 1 from sqlite_master where type = 'table' and name = 'evaluation_history'")->hashes->[0] };
	return { ok => 0, error => 'the history table is not ready' } unless $has;
	my ($reports, $headlines) = (0, 0);
	my $now = &subs::rightNow();

	my $legacy = $legacy_setting_row->('evaluation_report', $app);
	if ($legacy) {
		my $report = eval { decode_json($legacy->{'plain'}) };
		if (ref $report eq 'HASH') {
			my $timestamp = $report->{'timestamp'} || $legacy->{'timestamp'} || $now;
			my $run = 'legacy-report:' . $app . ':' . $timestamp . ':' . substr(sha256_hex($legacy->{'plain'}), 0, 12);
			unless ($history_exists->($app, $run)) {
				my $payload = $history_payload->($report);
				my $row = $payload ? $history_insert->($app, 'report', $timestamp, $run, $payload, {
					device => $report->{'machine'} || 'legacy',
					model => $report->{'model'} || '',
					depth => $report->{'depth'} || '',
					tokens_in => $report->{'tokens_in'} || 0,
					tokens_out => $report->{'tokens_out'} || 0,
				}) : undef;
				$reports++ if $row;
				$snapshot_store->($app, $report->{'snapshot'}) if ref $report->{'snapshot'};
			}
		}
		# Seal the legacy value in place unless it is already sealed.
		unless ($looks_sealed->($legacy->{'raw'})) {
			my $sealed = $history_seal->($legacy->{'plain'});
			if (defined $sealed) {
				&subs::db_query('update settings set value = ?, server_time = ? where rowid = ? and value = ?',
					$sealed, $now, $legacy->{'rid'}, $legacy->{'raw'});
			}
		}
		eval { &subs::cache_delete({ app => $app, context => 'evaluation_report' }) };
	}

	my $heads_row = $legacy_setting_row->('evaluation_headlines', $app);
	if ($heads_row) {
		my $heads = eval { decode_json($heads_row->{'plain'}) } || [];
		if (ref $heads eq 'ARRAY') {
			foreach my $head ( @{$heads} ) {
				next unless ref $head eq 'HASH' && defined $head->{'headline'} && length $head->{'headline'};
				my $timestamp = $head->{'timestamp'} || $heads_row->{'timestamp'} || $now;
				my $run = 'legacy-headline:' . $app . ':' . $timestamp . ':' . substr(sha256_hex(utf8::is_utf8($head->{'headline'}) ? encode_utf8($head->{'headline'}) : $head->{'headline'}), 0, 12);
				next if $history_exists->($app, $run);
				my $payload = {
					schema => $EVALUATION_HISTORY_SCHEMA,
					headline => $head->{'headline'},
					headline_only => 1,
					timestamp => $timestamp,
				};
				my $row = $history_insert->($app, 'headline', $timestamp, $run, $payload, { device => 'legacy' });
				$headlines++ if $row;
			}
		}
		unless ($looks_sealed->($heads_row->{'raw'})) {
			my $sealed = $history_seal->($heads_row->{'plain'});
			if (defined $sealed) {
				&subs::db_query('update settings set value = ?, server_time = ? where rowid = ? and value = ?',
					$sealed, $now, $heads_row->{'rid'}, $heads_row->{'raw'});
			}
		}
	}

	return { ok => 1, reports => $reports, headlines => $headlines };
}

1;
