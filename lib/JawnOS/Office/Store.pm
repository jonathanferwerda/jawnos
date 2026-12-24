package JawnOS::Office::Store;

# Office documents: the house-native editable unit (docs/office-roadmap.md
# §4.1, §5.1, §5.4). One office_document row holds the current envelope and
# model; office_revision is append-only history. A save must name the
# version it read: a stale save is refused and the losing model is kept as
# a conflict revision (version = the base it was written against, summary
# 'conflict copy, based on v<N>'), never discarded and never made head.
# office_asset rows name house files for embedded media; asset bytes travel
# by the file relay, not in the row (§5.4).
#
# Shape follows Stage's store (JawnOS::Stage::Store): own package, lazy
# idempotent DDL, {ok,...} returns, uuid/server_time/ost on every table so
# sync_table_list discovers them with no registration elsewhere. The same
# DDL lives in database/schema.sql and Domain::Migrations.

use strict;
use warnings;

use Cwd qw(abs_path);
use Mojo::JSON qw(decode_json encode_json);

my @SCHEMA = (
	'CREATE TABLE IF NOT EXISTS office_document (
		uuid VARCHAR(255) unique,
		kind VARCHAR(25),
		title VARCHAR(255),
		status VARCHAR(25),
		visibility VARCHAR(255),
		owner VARCHAR(255),
		person VARCHAR(255),
		source VARCHAR(25),
		source_uuid VARCHAR(255),
		appointment_uuid VARCHAR(255),
		version INTEGER,
		model LONGTEXT,
		created VARCHAR(25),
		modified VARCHAR(25),
		timestamp VARCHAR(25),
		server_time VARCHAR(255),
		device VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_office_document ON office_document (kind, status)',
	'CREATE INDEX IF NOT EXISTS idx2_office_document ON office_document (appointment_uuid)',
	'CREATE TABLE IF NOT EXISTS office_revision (
		uuid VARCHAR(255) unique,
		document_uuid VARCHAR(255),
		version INTEGER,
		summary VARCHAR(255),
		model LONGTEXT,
		export_path VARCHAR(500),
		timestamp VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_office_revision ON office_revision (document_uuid, version)',
	'CREATE TABLE IF NOT EXISTS office_asset (
		uuid VARCHAR(255) unique,
		document_uuid VARCHAR(255),
		file VARCHAR(500),
		mime VARCHAR(100),
		size INTEGER,
		sha256 VARCHAR(64),
		timestamp VARCHAR(25),
		server_time VARCHAR(255),
		ost VARCHAR(25)
	)',
	'CREATE INDEX IF NOT EXISTS idx1_office_asset ON office_asset (document_uuid)',
	'CREATE INDEX IF NOT EXISTS idx2_office_asset ON office_asset (sha256)',
);

my $SCHEMA_READY = 0;
my $DEFAULT_RETAIN_REVISIONS = 50;
my $MIN_RETAIN_REVISIONS = 5;
my $MAX_RETAIN_REVISIONS = 500;

sub _ensure_schema {
	return 1 if $SCHEMA_READY;
	my $ok = 1;
	for my $sql (@SCHEMA) {
		my $ran = eval { &subs::db_query($sql); 1 };
		$ok = 0 unless $ran;
	}
	$SCHEMA_READY = 1 if $ok;
	return $ok;
}

sub _now {
	my $now = eval { &subs::rightNow() };
	return defined $now && !ref $now ? $now : time() * 1000;
}

sub _uuid {
	my $uuid = eval { &subs::random_string_creator(21) };
	return defined $uuid && !ref $uuid && length $uuid ? $uuid : sprintf('%021d', int(rand(1e21)));
}

sub _device {
	my $device = eval { &subs::device_setter() };
	return defined $device && !ref $device ? $device : '';
}

sub _decode_model {
	my ($raw) = @_;
	return {} unless defined $raw && !ref $raw && length $raw;
	my $model = eval { decode_json($raw) };
	return ref $model eq 'HASH' ? $model : {};
}

sub _document_from_row {
	my ($row) = @_;
	return undef unless $row;
	my %doc = %{ $row };
	$doc{'model'} = _decode_model($doc{'model'});
	$doc{'version'} = 0 + ($doc{'version'} // 0);
	return \%doc;
}

sub _revision_from_row {
	my ($row) = @_;
	return undef unless $row;
	my %rev = %{ $row };
	$rev{'model'} = _decode_model($rev{'model'});
	$rev{'version'} = 0 + ($rev{'version'} // 0);
	$rev{'conflict'} = (($rev{'summary'} // '') =~ /^conflict/i) ? 1 : 0;
	return \%rev;
}

sub _document_row {
	my ($uuid) = @_;
	return undef unless defined $uuid && !ref $uuid && length $uuid;
	my $row = eval { &subs::db_query('select * from office_document where uuid = ?', $uuid)->hash } || undef;
	return _document_from_row($row);
}

sub _revision_insert {
	my ($document_uuid, $version, $summary, $model, $export_path) = @_;
	my $now = _now();
	my $rev_uuid = _uuid();
	my $ok = eval {
		&subs::db_insert('office_revision', {
			uuid          => $rev_uuid,
			document_uuid => $document_uuid,
			version       => 0 + $version,
			summary       => $summary // '',
			model         => encode_json($model || {}),
			export_path   => $export_path // '',
			timestamp     => $now,
			server_time   => $now,
			ost           => $now,
		});
		1;
	};
	return $ok ? { ok => 1, uuid => $rev_uuid, version => 0 + $version } : { ok => 0, error => 'the revision could not be written' };
}

# How many revisions each document keeps (§5.4). The setting is bounded so a
# typo cannot set retention to 0 (which would delete every old revision on the
# next save) or turn the table into an unbounded history.
sub office_revision_retain {
	my $raw = eval { &subs::setting_grabber({ app => 'office_app', setting => 'revision_retain' }) };
	return $DEFAULT_RETAIN_REVISIONS unless defined $raw && !ref $raw && $raw =~ /^\d+$/;
	my $value = 0 + $raw;
	return $DEFAULT_RETAIN_REVISIONS
		if $value < $MIN_RETAIN_REVISIONS || $value > $MAX_RETAIN_REVISIONS;
	return $value;
}

sub office_revision_retain_set {
	my ($value) = @_;
	$value = '' if ref $value;
	unless (defined $value && $value =~ /^\d+$/) {
		return { ok => 0, error => "revision retention must be a whole number from $MIN_RETAIN_REVISIONS to $MAX_RETAIN_REVISIONS" };
	}
	my $retain = 0 + $value;
	if ($retain < $MIN_RETAIN_REVISIONS || $retain > $MAX_RETAIN_REVISIONS) {
		return { ok => 0, error => "revision retention must be a whole number from $MIN_RETAIN_REVISIONS to $MAX_RETAIN_REVISIONS" };
	}
	my $saved = eval {
		&subs::setting_setter({ app => 'office_app', setting => 'revision_retain', value => "$retain" });
		1;
	};
	return { ok => 0, error => 'the retention setting could not be saved' } unless $saved;
	return { ok => 1, value => $retain };
}

# Retention (§5.4): keep the newest office_revision_retain() revisions per
# document (default 50). A revision an export or an appointment attachment
# names (export_path set) and every conflict copy are kept beyond that count.
sub _revision_prune {
	my ($document_uuid) = @_;
	my $rows = eval { &subs::db_query('select uuid, summary, export_path from office_revision where document_uuid = ? order by rowid desc', $document_uuid)->hashes } || [];
	my $retain = office_revision_retain();
	for (my $i = $retain; $i < scalar @{ $rows }; $i++) {
		my $row = $rows->[$i];
		next if defined $row->{'export_path'} && length $row->{'export_path'};
		next if ($row->{'summary'} // '') =~ /^conflict/;
		eval { &subs::db_delete('office_revision', { uuid => $row->{'uuid'} }) };
	}
	return 1;
}

sub office_document_create {
	my ($doc) = @_;
	return { ok => 0, error => 'a document must be an object' } unless ref $doc eq 'HASH';
	return { ok => 0, error => 'a document needs a kind' } unless defined $doc->{'kind'} && length $doc->{'kind'};
	return { ok => 0, error => 'a document needs a model' } unless ref $doc->{'model'} eq 'HASH';
	_ensure_schema();
	my $now = _now();
	my $uuid = (defined $doc->{'uuid'} && !ref $doc->{'uuid'} && length $doc->{'uuid'}) ? $doc->{'uuid'} : _uuid();
	my %row = (
		uuid             => $uuid,
		kind             => $doc->{'kind'},
		title            => (defined $doc->{'title'} && length $doc->{'title'}) ? $doc->{'title'} : 'Untitled document',
		status           => (defined $doc->{'status'} && length $doc->{'status'}) ? $doc->{'status'} : 'active',
		visibility       => $doc->{'visibility'} // '',
		owner            => $doc->{'owner'} // '',
		person           => $doc->{'person'} // '',
		source           => $doc->{'source'} // 'new',
		source_uuid      => $doc->{'source_uuid'} // '',
		appointment_uuid => $doc->{'appointment_uuid'} // '',
		version          => 1,
		model            => encode_json($doc->{'model'}),
		created          => $now,
		modified         => $now,
		timestamp        => $now,
		server_time      => $now,
		device           => _device(),
		ost              => $now,
	);
	my $ok = eval { &subs::db_insert('office_document', \%row); 1 };
	return { ok => 0, error => 'the document could not be written' } unless $ok;
	my $rev = _revision_insert($uuid, 1, (defined $doc->{'summary'} && length $doc->{'summary'}) ? $doc->{'summary'} : 'created', $doc->{'model'}, '');
	return { ok => 0, error => $rev->{'error'}} unless $rev->{'ok'};
	return { ok => 1, uuid => $uuid, version => 1, document => _document_row($uuid) };
}

sub office_document_get {
	my ($uuid) = @_;
	_ensure_schema();
	return _document_row($uuid);
}

sub office_document_list {
	my ($filter) = @_;
	_ensure_schema();
	$filter = {} unless ref $filter eq 'HASH';
	my @where;
	my @args;
	for my $key (qw(kind status owner appointment_uuid)) {
		next unless defined $filter->{$key} && length $filter->{$key};
		push @where, "$key = ?";
		push @args, $filter->{$key};
	}
	# Templates are office_document rows with status 'template'; the saved
	# document picker and the Guide list do not show them unless asked.
	unless (defined $filter->{'status'} && length $filter->{'status'}) {
		push @where, "coalesce(status, '') != 'template'" unless $filter->{'include_templates'};
	}
	my $sql = 'select * from office_document';
	$sql .= ' where ' . join(' and ', @where) if @where;
	$sql .= ' order by modified desc, rowid desc';
	my $rows = eval { &subs::db_query($sql, @args)->hashes } || [];
	my @list;
	for my $row (@{ $rows }) {
		my $doc = _document_from_row($row);
		delete $doc->{'model'};
		push @list, $doc;
	}
	return \@list;
}

# A version-checked save. $doc carries uuid and the new model (kind/title
# may be omitted to keep the stored ones). The conditional update is the
# compare-and-swap: it lands only while the stored version is still the one
# the caller read, so two prefork workers cannot both advance the head.
# Every string a document model holds, in a stable order, for search. Image
# sources and data URLs are skipped so a search never walks a megabyte of
# base64, and the depth/length caps keep a hostile or huge model bounded.
sub _model_text {
	my ($node, $depth, $budget) = @_;
	$depth = 0 unless defined $depth;
	$budget = [ 200_000 ] unless ref $budget eq 'ARRAY';
	return '' if !ref $node || $depth > 16 || $budget->[0] <= 0;
	my @parts;
	my $take = sub {
		my ($text) = @_;
		return '' unless defined $text && !ref $text;
		return '' if $text =~ /^\s*data:/i;
		$text = substr($text, 0, $budget->[0]);
		$budget->[0] -= length $text;
		return $text;
	};
	if (ref $node eq 'ARRAY') {
		for my $item ( @{$node} ) {
			last if $budget->[0] <= 0;
			my $text = ref $item ? _model_text($item, $depth + 1, $budget) : $take->($item);
			push @parts, $text if length $text;
		}
		return join ' ', @parts;
	}
	if (ref $node eq 'HASH') {
		for my $key ( sort keys %{$node} ) {
			next if $key eq 'src' || $key eq 'data' || $key eq 'image';
			last if $budget->[0] <= 0;
			my $value = $node->{$key};
			my $text = ref $value ? _model_text($value, $depth + 1, $budget) : $take->($value);
			push @parts, $text if length $text;
		}
	}
	return join ' ', @parts;
}

sub _search_snippet {
	my ($text, $needle) = @_;
	return '' unless defined $text && length $text && defined $needle && length $needle;
	my $at = index(lc $text, lc $needle);
	return '' if $at < 0;
	my $start = $at - 60;
	$start = 0 if $start < 0;
	my $piece = substr($text, $start, length($needle) + 120);
	$piece =~ s/\s+/ /g;
	$piece =~ s/^\s+|\s+$//g;
	$piece = '...' . $piece if $start > 0;
	$piece .= '...' if $start + length($piece) < length($text);
	return $piece;
}

# Search house documents by title and model text. A sealed private document is
# omitted entirely when the private grant is closed, so search cannot leak it.
# Returns { ok, term, count, documents => [ { uuid, kind, title, version,
# modified, visibility, snippet, in_title } ] }.
sub office_document_search {
	my ($term, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $q = defined $term && !ref $term ? $term : '';
	$q =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'name the words to search for' } unless length $q;
	return { ok => 0, error => 'the search words are too long' } if length $q > 200;
	my $limit = $opts->{'limit'} && $opts->{'limit'} =~ /^\d+$/ ? 0 + $opts->{'limit'} : 50;
	$limit = 50 if $limit < 1 || $limit > 200;
	my $needle = lc $q;
	my %filter;
	$filter{'kind'} = $opts->{'kind'} if defined $opts->{'kind'} && !ref $opts->{'kind'} && length $opts->{'kind'};
	my $listed = office_document_list(\%filter);
	my @matches;
	for my $summary ( @{$listed} ) {
		last if @matches >= $limit;
		next unless ref $summary eq 'HASH' && defined $summary->{'uuid'} && length $summary->{'uuid'};
		my $sealed_private = ($summary->{'visibility'} // '') eq 'private' && $opts->{'sealed_private'};
		next if $sealed_private;
		my $doc = office_document_get($summary->{'uuid'});
		next unless ref $doc eq 'HASH';
		my $title = $doc->{'title'} // '';
		my $in_title = index(lc $title, $needle) >= 0 ? 1 : 0;
		my $text = _model_text($doc->{'model'});
		my $snippet = $in_title ? '' : _search_snippet($text, $q);
		next unless $in_title || length $snippet;
		push @matches, {
			uuid       => $doc->{'uuid'},
			kind       => $doc->{'kind'} // '',
			title      => $title,
			version    => 0 + ($doc->{'version'} // 0),
			modified   => $doc->{'modified'} // '',
			visibility => $doc->{'visibility'} // '',
			in_title   => $in_title,
			snippet    => $snippet,
		};
	}
	return { ok => 1, term => $q, count => scalar @matches, documents => \@matches };
}

# --- templates --------------------------------------------------------------
# A template is an office_document row with status 'template'. It carries the
# same kind and model as the document it was saved from; creating a document
# from it copies the model into a fresh active row (the template stays put).
sub office_template_list {
	my ($filter) = @_;
	$filter = {} unless ref $filter eq 'HASH';
	my %wanted = %{ $filter };
	$wanted{'status'} = 'template';
	$wanted{'include_templates'} = 1;
	return office_document_list(\%wanted);
}

sub _template_title {
	my ($title, $fallback) = @_;
	$title = '' if !defined $title || ref $title;
	$title =~ s/^\s+|\s+$//g;
	$title = $fallback if !length $title && defined $fallback && !ref $fallback;
	$title = '' unless defined $title && !ref $title;
	$title =~ s/[\x00-\x1f]+//g;
	$title = substr($title, 0, 255);
	return length $title ? $title : 'Untitled document';
}

sub office_document_save_template {
	my ($uuid, $title) = @_;
	_ensure_schema();
	my $doc = (defined $uuid && !ref $uuid && length $uuid) ? office_document_get($uuid) : undef;
	return { ok => 0, not_found => 1, error => 'no such document' } unless $doc;
	return { ok => 0, error => 'a private document cannot be saved as a template' }
		if ($doc->{'visibility'} // '') eq 'private';
	my $clean = _template_title($title, $doc->{'title'});
	my $created = office_document_create({
		kind        => $doc->{'kind'},
		title       => $clean,
		status      => 'template',
		source      => 'template',
		source_uuid => $doc->{'uuid'},
		model       => (eval { decode_json(encode_json($doc->{'model'} // {})) } || {}),
		summary     => 'template from ' . ($doc->{'title'} // 'document'),
	});
	return { ok => 0, error => $created->{'error'} || 'the template could not be saved' } unless $created->{'ok'};
	return { ok => 1, uuid => $created->{'uuid'}, kind => $doc->{'kind'}, title => $clean, version => 1 };
}

sub office_document_new_from_template {
	my ($template_uuid, $title) = @_;
	_ensure_schema();
	my $template = (defined $template_uuid && !ref $template_uuid && length $template_uuid)
		? office_document_get($template_uuid) : undef;
	return { ok => 0, not_found => 1, error => 'no such template' } unless $template;
	return { ok => 0, error => 'that document is not a template' }
		unless ($template->{'status'} // '') eq 'template';
	my $clean = _template_title($title, $template->{'title'});
	my $created = office_document_create({
		kind        => $template->{'kind'},
		title       => $clean,
		source      => 'template',
		source_uuid => $template->{'uuid'},
		model       => (eval { decode_json(encode_json($template->{'model'} // {})) } || {}),
		summary     => 'from template ' . ($template->{'title'} // ''),
	});
	return { ok => 0, error => $created->{'error'} || 'the document could not be created from the template' } unless $created->{'ok'};
	return { ok => 1, uuid => $created->{'uuid'}, kind => $template->{'kind'}, title => $clean, version => 1 };
}

sub office_document_save {
	my ($doc, $expected_version, $opts) = @_;
	return { ok => 0, error => 'a save needs a document object' } unless ref $doc eq 'HASH';
	return { ok => 0, error => 'a document model is required' } unless ref $doc->{'model'} eq 'HASH';
	my $uuid = $doc->{'uuid'} // '';
	return { ok => 0, error => 'a save needs a document uuid' } unless !ref $uuid && length $uuid;
	return { ok => 0, error => 'a save needs the version it read' }
		unless defined $expected_version && !ref $expected_version && $expected_version =~ /^\d+$/ && 0 + $expected_version > 0;
	_ensure_schema();
	my $stored = _document_row($uuid);
	return { ok => 0, not_found => 1, error => 'no such document' } unless $stored;
	my $now = _now();
	my %data = (
		kind       => (defined $doc->{'kind'} && !ref $doc->{'kind'} && length $doc->{'kind'}) ? $doc->{'kind'} : $stored->{'kind'},
		title      => (defined $doc->{'title'} && !ref $doc->{'title'} && length $doc->{'title'}) ? $doc->{'title'} : $stored->{'title'},
		version    => 0 + $expected_version + 1,
		model      => encode_json($doc->{'model'}),
		modified   => $now,
		timestamp  => $now,
		server_time => $now,
		device     => _device(),
		ost        => $now,
	);
	# db_update answers a results object, not a row count, so the CAS is
	# judged by SQLite's own changes() on this connection after the UPDATE.
	my $ran = eval {
		&subs::db_query(
			'update office_document set kind = ?, title = ?, version = ?, model = ?, modified = ?, timestamp = ?, server_time = ?, device = ?, ost = ? where uuid = ? and version = ?',
			$data{'kind'}, $data{'title'}, $data{'version'}, $data{'model'}, $data{'modified'}, $data{'timestamp'}, $data{'server_time'}, $data{'device'}, $data{'ost'},
			$uuid, 0 + $expected_version
		);
		1;
	};
	my $changes = 0;
	if ($ran) {
		my $count = eval { &subs::db_query('select changes() as c')->hash } || {};
		$changes = 0 + ($count->{'c'} // 0);
	}
	unless ($changes == 1) {
		my $head = _document_row($uuid);
		return { ok => 0, stale => 1, error => 'the document is at a newer version', version => $head ? 0 + $head->{'version'} : 0 + $expected_version, document => $head };
	}
	my $summary = (ref $opts eq 'HASH' && defined $opts->{'summary'} && length $opts->{'summary'}) ? $opts->{'summary'} : 'save';
	my $rev = _revision_insert($uuid, 0 + $expected_version + 1, $summary, $doc->{'model'}, (ref $opts eq 'HASH' ? ($opts->{'export_path'} // '') : ''));
	unless ($rev->{'ok'}) {
		# The head has advanced without its snapshot. Say so in the log; the
		# document itself is intact and the next save snapshots it whole.
		eval { &subs::log_writer('office_document_save: document ' . $uuid . ' advanced to version ' . (0 + $expected_version + 1) . ' without its revision: ' . ($rev->{'error'} // '?')) };
	}
	_revision_prune($uuid);
	return { ok => 1, uuid => $uuid, version => 0 + $expected_version + 1, document => _document_row($uuid) };
}

# The losing copy of a stale save, kept for review (§5.4).
sub office_document_save_conflict {
	my ($uuid, $model, $base_version) = @_;
	return { ok => 0, error => 'a conflict copy needs a model' } unless ref $model eq 'HASH';
	_ensure_schema();
	my $stored = _document_row($uuid);
	return { ok => 0, not_found => 1, error => 'no such document' } unless $stored;
	my $base = (defined $base_version && !ref $base_version && $base_version =~ /^\d+$/) ? 0 + $base_version : $stored->{'version'};
	my $rev = _revision_insert($uuid, $base, 'conflict copy, based on v' . $base, $model, '');
	return { ok => 0, error => $rev->{'error'} } unless $rev->{'ok'};
	return { ok => 1, uuid => $rev->{'uuid'}, version => $base };
}

sub office_revision_list {
	my ($document_uuid) = @_;
	_ensure_schema();
	return [] unless defined $document_uuid && length $document_uuid;
	my $rows = eval { &subs::db_query('select * from office_revision where document_uuid = ? order by rowid desc', $document_uuid)->hashes } || [];
	my @list;
	for my $row (@{ $rows }) {
		my $rev = _revision_from_row($row);
		delete $rev->{'model'};
		push @list, $rev;
	}
	return \@list;
}

sub office_revision_get {
	my ($document_uuid, $version) = @_;
	_ensure_schema();
	return undef unless defined $document_uuid && length $document_uuid && defined $version && !ref $version && $version =~ /^\d+$/;
	my $row = eval { &subs::db_query('select * from office_revision where document_uuid = ? and version = ? order by rowid desc limit 1', $document_uuid, 0 + $version)->hash } || undef;
	return _revision_from_row($row);
}

sub office_revision_get_by_uuid {
	my ($rev_uuid) = @_;
	_ensure_schema();
	return undef unless defined $rev_uuid && !ref $rev_uuid && length $rev_uuid;
	my $row = eval { &subs::db_query('select * from office_revision where uuid = ?', $rev_uuid)->hash } || undef;
	return _revision_from_row($row);
}

# Restore appends the old model as a new head version; history is never
# rewritten (§5.4).
sub office_document_restore {
	my ($uuid, $version, $expected_version) = @_;
	_ensure_schema();
	my $rev = office_revision_get($uuid, $version);
	return { ok => 0, not_found => 1, error => 'no such revision' } unless $rev;
	return _restore_revision_row($uuid, $rev, $expected_version);
}

# Restore one exact revision by its uuid. A conflict copy shares its base
# version with the ordinary revision, so a version lookup picks the newer row;
# the History panel names the row it means.
sub office_document_restore_by_revision {
	my ($uuid, $revision_uuid, $expected_version) = @_;
	_ensure_schema();
	my $rev = (defined $revision_uuid && !ref $revision_uuid && length $revision_uuid)
		? office_revision_get_by_uuid($revision_uuid) : undef;
	return { ok => 0, not_found => 1, error => 'no such revision' } unless $rev;
	return { ok => 0, not_found => 1, error => 'no such revision for that document' }
		unless (($rev->{'document_uuid'} // '') eq ($uuid // ''));
	return _restore_revision_row($uuid, $rev, $expected_version);
}

sub _restore_revision_row {
	my ($uuid, $rev, $expected_version) = @_;
	my $doc = _document_row($uuid);
	return { ok => 0, not_found => 1, error => 'no such document' } unless $doc;
	return office_document_save(
		{ uuid => $uuid, kind => $doc->{'kind'}, title => $doc->{'title'}, model => $rev->{'model'} },
		$expected_version,
		{ summary => 'restore v' . (0 + $rev->{'version'}) }
	);
}

# Append an explicit revision row without advancing the head. The confirmed
# Replace attachment press records what it replaced here; the document model
# itself is unchanged (the export is the new file, not a new head version).
sub office_document_note_revision {
	my ($uuid, $version, $summary, $model, $export_path) = @_;
	return _revision_insert($uuid, $version, $summary, $model, $export_path);
}

sub office_asset_put {
	my ($asset) = @_;
	return { ok => 0, error => 'an asset must be an object' } unless ref $asset eq 'HASH';
	_ensure_schema();
	my $now = _now();
	my $timestamp = (defined $asset->{'timestamp'} && !ref $asset->{'timestamp'} && $asset->{'timestamp'} =~ /^\d+$/)
		? 0 + $asset->{'timestamp'}
		: $now;
	my $uuid = (defined $asset->{'uuid'} && !ref $asset->{'uuid'} && length $asset->{'uuid'}) ? $asset->{'uuid'} : _uuid();
	my $ok = eval {
		&subs::db_insert('office_asset', {
			uuid          => $uuid,
			document_uuid => $asset->{'document_uuid'} // '',
			file          => $asset->{'file'} // '',
			mime          => $asset->{'mime'} // '',
			size          => 0 + ($asset->{'size'} // 0),
			sha256        => $asset->{'sha256'} // '',
			timestamp     => $timestamp,
			server_time   => $now,
			ost           => $now,
		});
		1;
	};
	return $ok ? { ok => 1, uuid => $uuid } : { ok => 0, error => 'the asset could not be written' };
}

sub office_asset_get {
	my ($uuid) = @_;
	_ensure_schema();
	return undef unless defined $uuid && !ref $uuid && length $uuid;
	my $row = eval { &subs::db_query('select * from office_asset where uuid = ?', $uuid)->hash } || undef;
	return $row;
}

sub office_asset_list {
	my ($document_uuid) = @_;
	_ensure_schema();
	return [] unless defined $document_uuid && length $document_uuid;
	my $rows = eval { &subs::db_query('select * from office_asset where document_uuid = ? order by rowid desc', $document_uuid)->hashes } || [];
	return $rows;
}

# Collect assets no model references (§4.5, §5.4). Every current document model
# and every revision model is scanned for an `asset` id; an asset row that no
# model names is garbage, and so is its house file. A young unreferenced asset
# is kept: an upload lands a row before its first save, and the document may
# still be in the browser. Files outside document_location/Office/assets (an
# older row, a test fixture) are never unlinked. Dry by default: pass
# apply => 1 to delete. Returns the plan either way, so a caller can report it.
sub office_asset_gc {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	_ensure_schema();
	my $apply = $opts->{'apply'} ? 1 : 0;
	my $min_age_ms;
	if (defined $opts->{'min_age_ms'} && !ref $opts->{'min_age_ms'} && $opts->{'min_age_ms'} =~ /^\d+$/) {
		$min_age_ms = 0 + $opts->{'min_age_ms'};
	}
	else {
		my $hours = (defined $opts->{'min_age_hours'} && !ref $opts->{'min_age_hours'} && $opts->{'min_age_hours'} =~ /^\d+(?:\.\d+)?$/)
			? 0 + $opts->{'min_age_hours'}
			: 24;
		$hours = 0 if $hours < 0;
		$min_age_ms = int($hours * 3600000);
	}
	my $now = _now();

	# Every id any head or revision names. The walk is deliberately generous:
	# any `asset` string key counts, so a future shape is not collected by a
	# scan that only knew today's image shapes.
	my %referenced;
	my $collect_refs = sub {
		my ($model) = @_;
		return unless ref $model eq 'HASH' || ref $model eq 'ARRAY';
		my $walk;
		$walk = sub {
			my ($value, $depth) = @_;
			return if $depth > 20;
			if (ref $value eq 'ARRAY') {
				$walk->($_, $depth + 1) for @{$value};
				return;
			}
			return unless ref $value eq 'HASH';
			my $asset = $value->{'asset'};
			if (defined $asset && !ref $asset && $asset =~ /^[A-Za-z0-9_-]{1,64}$/) {
				$referenced{$asset} = 1;
			}
			$walk->($value->{$_}, $depth + 1) for keys %{$value};
		};
		$walk->($model, 0);
	};
	my $docs = eval { &subs::db_query('select model from office_document')->hashes } || [];
	$collect_refs->(_decode_model($_->{'model'})) for @{$docs};
	my $revs = eval { &subs::db_query('select model from office_revision')->hashes } || [];
	$collect_refs->(_decode_model($_->{'model'})) for @{$revs};

	my $base = &subs::setting_grabber({ app => 'misc', setting => 'document_location' });
	$base = &subs::home($base || '~') . '/Office/assets';
	$base =~ s{/+\z}{};
	my $base_real = eval { abs_path($base) };

	my $assets = eval { &subs::db_query('select * from office_asset order by rowid asc')->hashes } || [];
	my (@items, @skipped, @errors);
	my ($kept_ref, $kept_young, $files_deleted, $rows_deleted) = (0, 0, 0, 0);
	for my $row ( @{$assets} ) {
		my $uuid = $row->{'uuid'} // '';
		next unless length $uuid;
		if ($referenced{$uuid}) {
			$kept_ref++;
			next;
		}
		my $timestamp = 0 + ($row->{'timestamp'} // 0);
		if ($min_age_ms > 0 && $timestamp && ($now - $timestamp) < $min_age_ms) {
			$kept_young++;
			push @skipped, { uuid => $uuid, reason => 'young', timestamp => $timestamp };
			next;
		}
		my $file = $row->{'file'} // '';
		my $managed = 0;
		if (length $file) {
			my $real = eval { abs_path($file) };
			if (defined $real && -e $real) {
				unless (defined $base_real && index($real, $base_real . '/') == 0) {
					push @skipped, { uuid => $uuid, reason => 'unmanaged file', file => $file };
					next;
				}
				if ($real =~ /\.enc\z/i) {
					push @skipped, { uuid => $uuid, reason => 'sealed file', file => $file };
					next;
				}
				$managed = 1;
				if ($apply) {
					unless (unlink $real) {
						push @errors, { uuid => $uuid, file => $file, error => 'the file could not be removed' };
						next;
					}
					$files_deleted++;
				}
			}
			elsif (-e $file) {
				# Exists but did not resolve (a broken link); leave it to a person.
				push @skipped, { uuid => $uuid, reason => 'unresolved file', file => $file };
				next;
			}
		}
		push @items, {
			uuid          => $uuid,
			document_uuid => $row->{'document_uuid'} // '',
			file          => $file,
			mime          => $row->{'mime'} // '',
			size          => 0 + ($row->{'size'} // 0),
			timestamp     => $timestamp,
			managed       => $managed,
		};
		if ($apply) {
			my $deleted = eval { &subs::db_delete('office_asset', { uuid => $uuid }); 1 };
			if ($deleted) { $rows_deleted++; }
			else { push @errors, { uuid => $uuid, error => 'the row could not be removed' }; }
		}
	}

	# A per-document folder left empty by the collection goes too.
	my $dirs_removed = 0;
	if ($apply && defined $base_real && -d $base_real) {
		if (opendir(my $dh, $base_real)) {
			for my $entry ( readdir $dh ) {
				next if $entry eq '.' || $entry eq '..';
				my $dir = $base_real . '/' . $entry;
				next unless -d $dir && !-l $dir;
				$dirs_removed++ if eval { rmdir $dir; 1 };
			}
			closedir $dh;
		}
	}

	return {
		ok            => 1,
		apply         => $apply,
		min_age_ms    => $min_age_ms,
		scanned       => scalar @{$assets},
		referenced    => scalar keys %referenced,
		kept_referenced => $kept_ref,
		kept_young    => $kept_young,
		collected     => scalar @items,
		files_deleted => $files_deleted,
		rows_deleted  => $rows_deleted,
		dirs_removed  => $dirs_removed,
		items         => \@items,
		skipped       => \@skipped,
		errors        => \@errors,
	};
}

1;
