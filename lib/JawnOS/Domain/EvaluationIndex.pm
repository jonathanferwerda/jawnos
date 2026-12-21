package subs;

# EvaluationIndex: a machine-local, vector-only index over Evaluation reports.
#
# The corpus is the sealed evaluation_history. The index stores no report text:
# one row per report with the report uuid, scope, timestamp, body hash, model,
# dimension and vector. A query embeds the question, ranks the vectors, and then
# opens just the winning sealed reports for their headline and excerpt.
#
# It is separate from the Guide's help index and the code index. The embed
# service is shared: the model defaults to the Guide's index model (nomic by
# default) so the hub still loads one model. The file lives in run/ and never
# syncs; a rebuild is incremental by the report's body hash.
#
# The index is off until mail/evaluation_semantic is on. When it is on,
# evaluation_agent asks for a few analogues before the model call and appends
# the new report after it; scripts/evaluation_index.pl builds the history or
# reports status without a web request.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use File::Basename ();
use File::Path ();
use JSON::PP ();
use Mojo::JSON qw(decode_json);

our $EVALUATION_INDEX_MAX_CHARS = 4000;
our $EVALUATION_INDEX_LIMIT = 3;
our $EVALUATION_INDEX_MAX_LIMIT = 20;
our $EVALUATION_INDEX_MODEL = 'nomic-embed-text';
our $EVALUATION_INDEX_RETRY_MS = 3600000;
our $EVALUATION_INDEX_PRIVACY  = 1;

# Reports carry private/house data, so the embedded text, the query text and any
# excerpt returned for a match go through the fixed-label privacy filter.
my $EVALUATION_INDEX_PRIVACY_FILE = do { my $f = __FILE__; $f =~ s{/[^/]+$}{}; "$f/PrivacyFilter.pm" };
sub _evaluation_index_privacy_state {
	return undef unless -f $EVALUATION_INDEX_PRIVACY_FILE;
	unless (defined &subs::privacy_filter_index_state) {
		eval { require $EVALUATION_INDEX_PRIVACY_FILE; 1 } or return undef;
	}
	return eval { subs::privacy_filter_index_state() };
}
sub _evaluation_index_privacy_text {
	my ($state, $text) = @_;
	return $text unless defined $text && !ref $text && length $text;
	# Fail closed: without a usable state or when the filter dies, never hand
	# the raw text back to a caller that will store or show it.
	return '[redacted]' unless ref $state eq 'HASH';
	my $out = eval { &subs::privacy_filter_apply($state, $text) };
	return defined $out ? $out : '[redacted]';
}

my $index_db = sub {
	my ($path, $create) = @_;
	require DBI;
	my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
		RaiseError => 0, PrintError => 0, ReadOnly => ($create ? 0 : 1),
	});
	return undef unless $dbh;
	if ($create) {
		my $dir = File::Basename::dirname($path);
		File::Path::make_path($dir) unless -d $dir;
		$dbh->do('create table if not exists report (uuid text primary key, app text, timestamp int, body_hash text, model text, dim int, vector blob)');
		$dbh->do('create index if not exists idx1_report on report (app, timestamp)');
		$dbh->do('create table if not exists meta (k text primary key, v text)');
	}
	return $dbh;
};

my $index_text = sub {
	my ($report, $state) = @_;
	return '' unless ref $report eq 'HASH';
	my $headline = $report->{'headline'} // '';
	my $text = $report->{'text'} // '';
	my $all = length $headline ? ($headline . "\n\n" . $text) : $text;
	$all =~ s/\s+/ /g;
	$all =~ s/^\s+|\s+$//g;
	$all = substr($all, 0, $EVALUATION_INDEX_MAX_CHARS);
	return _evaluation_index_privacy_text($state, $all);
};

my $index_hash = sub {
	my ($report, $text) = @_;
	# The index only needs to know whether the embedded text changed; the report's
	# own body hash covers the sealed JSON, which can differ without changing the
	# text. One rule for build and add keeps an incremental row reusable. The
	# report text is a Perl character string; the digest wants UTF-8 bytes.
	my $bytes = utf8::is_utf8($text) ? encode_utf8($text) : $text;
	return sha256_hex(defined $bytes ? $bytes : '');
};

my $index_meta = sub {
	my ($dbh) = @_;
	my $rows = $dbh->selectall_arrayref('select k, v from meta', { Slice => {} }) || [];
	return { map { $_->{'k'} => $_->{'v'} } @{$rows} };
};

my $index_put_meta = sub {
	my ($dbh, $meta) = @_;
	foreach my $k ( sort keys %{$meta} ) {
		$dbh->do('insert or replace into meta (k, v) values (?,?)', undef, $k, $meta->{$k});
	}
};

my $index_query_text = sub {
	my ($app, $previous, $briefing) = @_;
	my @bits;
	push @bits, $app if defined $app && length $app;
	if (ref $previous eq 'HASH' && defined $previous->{'text'} && length $previous->{'text'}) {
		push @bits, substr($previous->{'text'}, 0, 2000);
	}
	elsif (ref $briefing eq 'HASH') {
		push @bits, @{ $briefing->{'constructs'} || [] };
		push @bits, map { $_->{'task'} // '' } @{ $briefing->{'tasks'} || [] };
		push @bits, map { $_->{'app'} // '' } @{ $briefing->{'related'} || [] };
		push @bits, map { $_->{'app'} // '' } @{ $briefing->{'around'} || [] };
		push @bits, map { join(' ', grep { defined && length } ($_->{'measure'} // ''), ($_->{'direction'} // '')) } @{ $briefing->{'conditions'} || [] };
		foreach my $window ( values %{ $briefing->{'windows'} || {} } ) {
			next unless ref $window eq 'HASH' && ref $window->{'kinds'} eq 'ARRAY';
			push @bits, map { $_->{'name'} // $_->{'model'} // '' } @{ $window->{'kinds'} };
		}
	}
	my $text = join '. ', grep { defined && length } @bits;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return substr($text, 0, 2000);
};

my $index_setting = sub {
	my ($setting) = @_;
	my $v = eval { &setting_grabber({ app => 'mail', setting => $setting }) };
	if (!defined $v || ref $v || !length $v) {
		$v = eval { &setting_grabber({ app => 'mail', setting => $setting, device => 'all' }) };
	}
	return (defined $v && !ref $v) ? $v : '';
};

sub evaluation_index_path {
	my $dir = eval { &runtime_dir() };
	$dir = '.' unless defined $dir && length $dir;
	return $dir . '/evaluation_index.db';
}

# The model: an explicit setting wins; otherwise the Guide's model-backed index
# is the house's prose embedder; otherwise the benchmark's winner.
sub evaluation_index_model {
	my $set = $index_setting->('evaluation_index_model');
	if (length $set) {
		$set =~ s/^\s+|\s+$//g;
		return $set if length $set;
	}
	my $guide = eval { &semantic_index_path() };
	if (defined $guide && length $guide && -f $guide) {
		my $raw = eval { do { local $/; open(my $fh, '<', $guide) or die $!; <$fh> } };
		my $index = eval { decode_json($raw // '') };
		if (ref $index eq 'HASH' && (($index->{'backend'} // 'hashed') ne 'hashed')
			&& defined $index->{'model'} && length $index->{'model'}) {
			return $index->{'model'};
		}
	}
	return $EVALUATION_INDEX_MODEL;
}

sub evaluation_index_mode {
	my $v = $index_setting->('evaluation_semantic');
	$v =~ s/^\s+|\s+$//g;
	return 'off' unless length $v;
	return 'on' if $v =~ /^(?:1|on|yes|true)$/i;
	return 'ab' if $v =~ /^ab$/i;
	return 'off';
}

sub evaluation_index_enabled {
	return &evaluation_index_mode() ne 'off' ? 1 : 0;
}

# A/B is a weekly switchback per scope: the same app is on one week and off
# the next, so a time trend does not become a model effect. `on` is always on,
# `off`/blank is always off. A global scope is never in the experiment.
sub evaluation_index_arm {
	my ($app, $now) = @_;
	my $mode = &evaluation_index_mode();
	return 0 if $mode eq 'off';
	return 1 if $mode eq 'on';
	return 0 unless defined $app && length $app && $app ne '__president';
	$now ||= &rightNow();
	my $week = int($now / (7 * 86400000));
	my $hash = sha256_hex($app . '|' . $week);
	return (hex(substr($hash, 0, 2)) % 2) ? 1 : 0;
}

# Build or refresh the index. A report whose uuid + body hash + model match
# keeps its vector; only the delta reaches the embedder. The index never holds
# report text.
sub evaluation_index_build {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $model = $opts->{'model'} // &evaluation_index_model();
	my $path = $opts->{'path'} // &evaluation_index_path();
	my $started = time;
	my $limit = $opts->{'limit'} // 5000;
	my $reports = &evaluation_history_reports('*', $limit);
	return { ok => 0, error => 'no reports to index' } unless ref $reports eq 'ARRAY' && @{$reports};
	my $dbh = $index_db->($path, 1);
	return { ok => 0, error => 'could not open the report index' } unless $dbh;

	my %existing;
	my $old_rows = $dbh->selectall_arrayref('select uuid, body_hash, model, dim, vector from report', { Slice => {} }) || [];
	foreach my $row ( @{$old_rows} ) {
		$existing{ $row->{'uuid'} } = $row if defined $row->{'uuid'} && length($row->{'vector'} // '');
	}
	my $meta = $index_meta->($dbh);
	if (defined $meta->{'model'} && length $meta->{'model'} && $meta->{'model'} ne $model) {
		%existing = ();
	}

	my $privacy_state = _evaluation_index_privacy_state();
	my (@need, @texts);
	foreach my $i ( 0 .. $#{$reports} ) {
		my $report = $reports->[$i];
		my $text = $index_text->($report, $privacy_state);
		my $hash = $index_hash->($report, $text);
		$reports->[$i]->{'text_for_index'} = $text;
		$reports->[$i]->{'hash_for_index'} = $hash;
		my $old = $existing{ $report->{'uuid'} // '' };
		if ($old && ($old->{'body_hash'} // '') eq $hash && ($old->{'model'} // '') eq $model) {
			$reports->[$i]->{'vector_for_index'} = $old->{'vector'};
			$reports->[$i]->{'dim_for_index'} = $old->{'dim'};
		}
		else {
			push @need, $i;
			push @texts, $text;
		}
	}

	my $dim = int($meta->{'dim'} // 0);
	if (@need) {
		my $batch = int($opts->{'batch'} // 32);
		$batch = 1 if $batch < 1;
		$batch = 256 if $batch > 256;
		for (my $i = 0; $i < @texts; $i += $batch) {
			# Keep the enclosing resident loop's lease fresh between batches.
			&subs::subprocessor_keepalive();
			my $last = $i + $batch - 1 < $#texts ? $i + $batch - 1 : $#texts;
			my @slice = @texts[$i .. $last];
			my $emb = &_semantic_embed(\@slice, $model, {
				batch => scalar @slice, request_timeout => 300, connect_timeout => 8,
			});
			unless (ref $emb eq 'HASH' && $emb->{'ok'}) {
				$dbh->disconnect;
				return { ok => 0, error => ($emb->{'error'} // 'the embedding call failed'), path => $path };
			}
			$dim = $emb->{'dim'} // $dim;
			for my $k ( 0 .. $#slice ) {
				my $idx = $need[$i + $k];
				my @vec = map { 0 + $_ } @{ $emb->{'embeddings'}->[$k] || [] };
				&_semantic_normalize(\@vec);
				$reports->[$idx]->{'vector_for_index'} = pack('f*', @vec);
				$reports->[$idx]->{'dim_for_index'} = scalar @vec;
				$dim ||= scalar @vec;
			}
			&subs::subprocessor_keepalive();
		}
	}

	my $max_timestamp = 0;
	$dbh->begin_work;
	$dbh->do('delete from report');
	my $ins = $dbh->prepare('insert or replace into report (uuid, app, timestamp, body_hash, model, dim, vector) values (?,?,?,?,?,?,?)');
	my $n = 0;
	foreach my $report ( @{$reports} ) {
		my $vec = $report->{'vector_for_index'};
		next unless defined $vec && length $vec;
		my $ts = int($report->{'timestamp'} // 0);
		$max_timestamp = $ts if $ts > $max_timestamp;
		$ins->execute(
			$report->{'uuid'} // '', $report->{'app'} // '', $ts,
			$report->{'hash_for_index'} // '', $model,
			$report->{'dim_for_index'} // 0, $vec,
		);
		$n++;
	}
	$index_put_meta->($dbh, {
		model => $model, dim => $dim, count => $n,
		max_timestamp => $max_timestamp, built_at => &rightNow(),
		privacy => $EVALUATION_INDEX_PRIVACY,
	});
	$dbh->commit;
	$dbh->disconnect;
	return {
		ok => 1, path => $path, model => $model, count => $n,
		embedded => scalar @need, dim => $dim, seconds => time - $started,
	};
}

# Append one report after a successful evaluation run. A model mismatch is a
# rebuild request, not a silent mix of vectors.
sub evaluation_index_add {
	my ($app, $report, $uuid, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return { ok => 0, error => 'the report index is off' } unless &evaluation_index_enabled();
	return { ok => 0, error => 'no report row id' } unless defined $uuid && length $uuid;
	return { ok => 0, error => 'not a report' } unless ref $report eq 'HASH';
	my $path = $opts->{'path'} // &evaluation_index_path();
	my $model = &evaluation_index_model();
	my $dbh = $index_db->($path, 1);
	return { ok => 0, error => 'could not open the report index' } unless $dbh;
	my $meta = $index_meta->($dbh);
	if (defined $meta->{'model'} && length $meta->{'model'} && $meta->{'model'} ne $model) {
		$dbh->disconnect;
		return { ok => 0, error => 'the report index was built with another model; rebuild it' };
	}
	my $privacy_state = _evaluation_index_privacy_state();
	my $text = $index_text->($report, $privacy_state);
	return { ok => 0, error => 'the report has no text' } unless length $text;
	my $hash = $index_hash->($report, $text);
	my $old = $dbh->selectrow_hashref('select body_hash, model from report where uuid = ?', undef, $uuid) || {};
	if (($old->{'body_hash'} // '') eq $hash && ($old->{'model'} // '') eq $model) {
		$dbh->disconnect;
		return { ok => 1, reused => 1, uuid => $uuid };
	}
	my $emb = &_semantic_embed([$text], $model, { batch => 1, request_timeout => 60, connect_timeout => 8 });
	unless (ref $emb eq 'HASH' && $emb->{'ok'}) {
		$dbh->disconnect;
		return { ok => 0, error => ($emb->{'error'} // 'the embedding call failed') };
	}
	my @vec = map { 0 + $_ } @{ $emb->{'embeddings'}->[0] || [] };
	&_semantic_normalize(\@vec);
	my $ts = int($report->{'timestamp'} // 0);
	$dbh->do('insert or replace into report (uuid, app, timestamp, body_hash, model, dim, vector) values (?,?,?,?,?,?,?)',
		undef, $uuid, (defined $app && length $app ? $app : ($report->{'app'} // '')), $ts, $hash, $model, scalar(@vec), pack('f*', @vec));
	my ($count, $max) = $dbh->selectrow_array('select count(*), coalesce(max(timestamp),0) from report');
	$index_put_meta->($dbh, {
		model => $model, dim => scalar(@vec), count => ($count // 0),
		max_timestamp => ($max // 0), built_at => &rightNow(),
		privacy => $EVALUATION_INDEX_PRIVACY,
	});
	$dbh->disconnect;
	return { ok => 1, embedded => 1, uuid => $uuid, dim => scalar @vec };
}

# The nearest reports for a question. The vector search is local; the sealed
# history is opened only for the winners.
sub evaluation_index_query {
	my ($app, $text, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'no query' } unless length $text;
	my $path = $opts->{'path'} // &evaluation_index_path();
	my $privacy_state = _evaluation_index_privacy_state();
	$text = _evaluation_index_privacy_text($privacy_state, $text);
	my $limit = int($opts->{'limit'} // $EVALUATION_INDEX_LIMIT);
	$limit = 1 if $limit < 1;
	$limit = $EVALUATION_INDEX_MAX_LIMIT if $limit > $EVALUATION_INDEX_MAX_LIMIT;
	my $dbh = $index_db->($path, 0);
	return { ok => 0, error => 'the report index is not built' } unless $dbh;
	my $meta = $index_meta->($dbh);
	my $model = $meta->{'model'} // '';
	return { ok => 0, error => 'the report index has no model' } unless length $model;
	my $sql = 'select uuid, app, timestamp, dim, vector from report';
	my @bind;
	if (defined $app && length $app && $app ne '*') {
		$sql .= ' where app = ?';
		push @bind, $app;
	}
	my $rows = $dbh->selectall_arrayref($sql, { Slice => {} }, @bind) || [];
	$dbh->disconnect;
	return { ok => 0, error => 'the report index is empty' } unless @{$rows};
	my $emb = &_semantic_embed([$text], $model, { batch => 1, request_timeout => 30, connect_timeout => 8 });
	return { ok => 0, error => ($emb->{'error'} // 'the embedding call failed') }
		unless ref $emb eq 'HASH' && $emb->{'ok'};
	my @query = map { 0 + $_ } @{ $emb->{'embeddings'}->[0] || [] };
	return { ok => 0, error => 'the query embedding is empty' } unless @query;
	&_semantic_normalize(\@query);
	my @scored;
	foreach my $row ( @{$rows} ) {
		my @vec = unpack('f*', $row->{'vector'} // '');
		next unless @vec && @vec == @query;
		my $dot = 0;
		$dot += $vec[$_] * $query[$_] for 0 .. $#query;
		push @scored, { %{$row}, score => $dot };
	}
	@scored = sort { $b->{'score'} <=> $a->{'score'} || ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @scored;
	@scored = @scored[0 .. $limit - 1] if @scored > $limit;
	my $zone = eval { &clock_zone_house() } || '';
	my @matches;
	foreach my $row ( @scored ) {
		my $report = &evaluation_history_report_by_uuid($row->{'uuid'});
		next unless ref $report eq 'HASH' && defined $report->{'text'} && length $report->{'text'};
		my @lines = split /\n/, $report->{'text'};
		my $headline = $report->{'headline'} // '';
		if (!length $headline) {
			$headline = shift @lines;
			$headline = '' unless defined $headline;
		}
		my $excerpt = join ' ', @lines;
		$excerpt =~ s/\s+/ /g;
		$excerpt =~ s/^\s+|\s+$//g;
		$excerpt = substr($excerpt, 0, 500);
		$headline = _evaluation_index_privacy_text($privacy_state, $headline);
		$excerpt = _evaluation_index_privacy_text($privacy_state, $excerpt);
		my $at = length $zone
			? eval { &clock_zone_text($row->{'timestamp'}, $zone) }
			: $row->{'timestamp'};
		$at = $row->{'timestamp'} unless defined $at && length $at;
		push @matches, {
			uuid => $row->{'uuid'}, app => $row->{'app'}, timestamp => $row->{'timestamp'},
			at => $at, headline => $headline, excerpt => $excerpt,
			score => sprintf('%.3f', $row->{'score'}),
		};
	}
	return { ok => 1, model => $model, dim => scalar @query, matches => \@matches };
}

sub evaluation_index_analogues {
	my ($app, $text, $limit) = @_;
	my $found = &evaluation_index_query($app, $text, { limit => ($limit // $EVALUATION_INDEX_LIMIT) });
	return [] unless ref $found eq 'HASH' && $found->{'ok'};
	return $found->{'matches'} || [];
}

sub evaluation_index_query_text {
	my ($app, $previous, $briefing) = @_;
	my $state = _evaluation_index_privacy_state();
	return _evaluation_index_privacy_text($state, $index_query_text->($app, $previous, $briefing));
}

sub evaluation_index_report {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $path = $opts->{'path'} // &evaluation_index_path();
	my $dbh = $index_db->($path, 0);
	return { ok => 0, path => $path, error => 'not built' } unless $dbh;
	my $meta = $index_meta->($dbh);
	my ($count) = $dbh->selectrow_array('select count(*) from report');
	$dbh->disconnect;
	return {
		ok => 1, path => $path, enabled => &evaluation_index_enabled(),
		%{$meta}, reports => ($count // 0),
	};
}

# The index lags if the history gained or lost a report, or its newest report
# moved, or the chosen model changed.
sub evaluation_index_due {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return 0 unless &evaluation_index_enabled();
	my $report = &evaluation_index_report($opts);
	return 1 unless ref $report eq 'HASH' && $report->{'ok'};
	return 1 if (($report->{'model'} // '') ne &evaluation_index_model());
	return 1 if (($report->{'privacy'} // 0) + 0) != $EVALUATION_INDEX_PRIVACY;
	my $row = eval {
		&db_query("select count(*) as n, coalesce(max(cast(timestamp as integer)),0) as m from evaluation_history where kind = 'report'")->hashes->[0];
	};
	return 0 unless ref $row eq 'HASH';
	return 1 if (($row->{'n'} // 0) + 0) != (($report->{'reports'} // 0) + 0);
	return 1 if (($row->{'m'} // 0) + 0) != (($report->{'max_timestamp'} // 0) + 0);
	return 0;
}

# The slow-loop tick: build on this machine when the synced history moved, with
# a non-blocking lock and an hour's backoff after a failure. Every machine that
# can run an evaluation keeps its own vector file this way.
sub evaluation_index_tick {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return 0 unless &evaluation_index_enabled();
	my $path = $opts->{'path'} // &evaluation_index_path();
	my $now = &rightNow();
	my $last = eval { &cache_get({ app => '__president', context => 'evaluation_index_attempt', subcontext => 'tick' }) } || {};
	# The cooldown is for a failed attempt; a successful build must not swallow a
	# request that arrives a moment later.
	return 0 if ref $last eq 'HASH' && !$last->{'ok'} && ($last->{'at'} || 0)
		&& ($now - $last->{'at'}) < $EVALUATION_INDEX_RETRY_MS;
	my $request = eval { &setting_grabber({ app => '__president', setting => 'evaluation_index_request', device => 'all' }) } || '';
	my ($request_at) = $request =~ /^(\d+)/;
	$request_at ||= 0;
	my $requested = $request_at > (($last->{'request'} || 0) + 0);
	return 0 unless $requested || &evaluation_index_due($opts);
	my $dir = File::Basename::dirname($path);
	File::Path::make_path($dir) unless -d $dir;
	my $lock;
	unless (open($lock, '>>', $dir . '/evaluation_index.lock')) { return 0 }
	require Fcntl;
	unless (flock($lock, Fcntl::LOCK_EX() | Fcntl::LOCK_NB())) {
		close($lock);
		return 0;
	}
	my $result = eval { &evaluation_index_build({ %{$opts}, path => $path }) };
	my $ok = (ref $result eq 'HASH' && $result->{'ok'}) ? 1 : 0;
	eval {
		&cache_set({ app => '__president', context => 'evaluation_index_attempt', subcontext => 'tick', warranty => '1h' },
			{ at => $now, ok => $ok, error => ($result->{'error'} // ''),
		  request => ($ok ? $request_at : (($last->{'request'} || 0) + 0)) });
		flock($lock, Fcntl::LOCK_UN());
		close($lock);
	};
	return $ok;
}

# Ask every machine to refresh its own index after a report lands. The setting
# is house-wide, so a peer that has the history synced but not the new report in
# its vector file sees the request on its next tick.
sub evaluation_index_request {
	my ($reason) = @_;
	my $now = &rightNow();
	my $value = $now . '|' . (defined $reason && length $reason ? $reason : 'evaluation run');
	eval {
		&setting_setter({ app => '__president', setting => 'evaluation_index_request',
			value => $value, device => 'all', timestamp => $now });
	};
	return $now;
}

1;
