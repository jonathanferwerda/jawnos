# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Loader.pm perl/gb/01_state_and_defaults.pl scripts/jawncode_index_status.pl database/schema.sql docs/jawncode-index.md
# covers:    Stage 3A makes the merged agent_tools row the source of truth: a
#            merge writes only a small schema-2 marker (not an N-row manifest),
#            a peer's merged row reaches the snapshot without the setting, a
#            disable leaves the derived index, an incremental refresh decodes
#            only changed rows, a schema mismatch rebuilds, an old full-bundle
#            manifest still reads, the status counts describe the lag, and the
#            local index tables are excluded from sync. Fixtures only.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::JSON qw(decode_json encode_json);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

# Every mockable name is loaded before a local stub replaces it: a later
# require would compile the real sub over the stub.
subs::preload($_) for qw(
	agent_tool_definition_validate agent_tool_get agent_tool_merge agent_tool_disable
	agent_tool_active_definitions agent_tool_active_cache_clear _agent_tool_rows
	jawncode_index_snapshot jawncode_index_search jawncode_index_get
	jawncode_index_refresh jawncode_index_status
	_agent_tool_manifest_doc setting_grabber setting_setter
	db_insert db_update db_delete db_query rightNow jawn_version capability_lang_hash
	sync_table_list
);

# This file's world is in memory: the FTS mirror has its own test (t/765), so
# force the term-map path rather than let detection reach a real database.
local $subs::JAWNCODE_INDEX_FTS = 0;

# ---- in-memory tables and settings -----------------------------------------
my (@ROWS, @INDEX, @META);
my %SETTINGS;
my ($uuid_seq, $clock) = (0, 1000);

sub setting_key {
	my ($setting) = @_;
	return join("\0", '__president', $setting, 'all');
}

sub matches {
	my ($row, $where) = @_;
	$where ||= {};
	for my $key ( sort keys %{$where} ) {
		my $want = $where->{$key};
		if (defined $want) {
			return 0 unless defined $row->{$key} && $row->{$key} eq $want;
		}
		else {
			return 0 if defined $row->{$key};
		}
	}
	return 1;
}

local *subs::_agent_tool_rows = sub {
	my ($table, $params) = @_;
	$params ||= {};
	my $source = $table eq 'agent_tools' ? \@ROWS
		: $table eq 'jawncode_index' ? \@INDEX
		: $table eq 'jawncode_index_meta' ? \@META
		: undef;
	return [] unless $source;
	return [ map { { %{$_} } } grep { matches($_, $params) } @{$source} ];
};

local *subs::setting_grabber = sub {
	my ($settings) = @_;
	return $SETTINGS{ setting_key($settings->{'setting'}) };
};

local *subs::setting_setter = sub {
	my ($settings) = @_;
	$SETTINGS{ setting_key($settings->{'setting'}) } = $settings->{'value'};
	return 1;
};

local *subs::db_insert = sub {
	my ($table, $row) = @_;
	$row = { %{ $row || {} } };
	if ($table eq 'agent_tools') { push @ROWS, $row; return 1 }
	if ($table eq 'jawncode_index') { push @INDEX, $row; return 1 }
	if ($table eq 'jawncode_index_meta') { push @META, $row; return 1 }
	return undef;
};

local *subs::db_update = sub {
	my ($table, $data, $where) = @_;
	my $source = $table eq 'agent_tools' ? \@ROWS
		: $table eq 'jawncode_index' ? \@INDEX
		: $table eq 'jawncode_index_meta' ? \@META
		: undef;
	return 0 unless $source;
	my $n = 0;
	for my $row ( @{$source} ) {
		next unless matches($row, $where);
		$row->{$_} = $data->{$_} for keys %{ $data || {} };
		$n++;
	}
	return $n;
};

local *subs::db_delete = sub {
	my ($table, $where) = @_;
	return 0 unless $table eq 'jawncode_index';
	my $before = scalar @INDEX;
	@INDEX = grep { !matches($_, $where) } @INDEX;
	return $before - scalar @INDEX;
};

# The index's freshness check uses one aggregate query so it never reads every
# spec. Answer it from the in-memory table and delegate everything else (notably
# sync_table_list's sqlite_master read) to the real query.
my $real_db_query = \&subs::db_query;
local *subs::db_query = sub {
	my ($sql, @params) = @_;
	if (defined $sql && $sql =~ /max\(updated_at\)/ && $sql =~ /from\s+agent_tools/) {
		my ($max, $n) = ('', 0);
		for my $row (@ROWS) {
			next unless ($row->{'kind'} // '') eq 'definition' && ($row->{'status'} // '') eq 'merged';
			$n++;
			my $u = $row->{'updated_at'} // '';
			$max = $u if $u gt $max;
		}
		return FakeResults->new({ n => $n, m => $max });
	}
	return $real_db_query->($sql, @params);
};

local *subs::rightNow = sub { return ++$clock };
local *subs::jawn_version = sub { return '9.9.9' };

package FakeResults;
sub new {
	my ($class, $row) = @_;
	return bless { row => $row }, $class;
}
sub hash  { return $_[0]{'row'} }
sub hashes { return [ $_[0]{'row'} ] }

package main;

sub reset_world {
	@ROWS = ();
	@INDEX = ();
	@META = ();
	%SETTINGS = ();
	subs::agent_tool_active_cache_clear();
	return 1;
}

# A merged definition row: the full spec in the table and nothing in the setting.
sub add_row {
	my ($source, %opts) = @_;
	my $valid = subs::agent_tool_definition_validate($source);
	die 'fixture source did not compile: ' . join(', ', @{ $valid->{'errors'} || [] })
		unless $valid->{'ok'};
	my $row = {
		uuid       => 'def-' . (++$uuid_seq),
		name       => $valid->{'name'},
		kind       => 'definition',
		status     => $opts{'status'} // 'merged',
		words      => $opts{'words'} // '',
		desc       => $opts{'desc'} // '',
		spec       => encode_json({ source => $valid->{'source'}, compiled => $valid->{'compiled'} }),
		spec_hash  => $valid->{'hash'},
		updated_at => $opts{'updated_at'} // ++$clock,
		note       => $opts{'note'} // '',
	};
	push @ROWS, $row;
	return $row;
}

sub marker_raw { return $SETTINGS{ setting_key('agent_definitions') } }
sub marker_doc { return decode_json(marker_raw() // '{}') }

# ---- fixtures ---------------------------------------------------------------
my $alpha_source = '(define-capability (alpha_volume)'
	. ' (words "lower the volume") (desc "make it quiet") (group :media)'
	. ' (surfaces :guide :voice) (slots (level string required))'
	. ' (does (app "sound" "set_target" (volume $level))))';
my $beta_source = '(define-capability (beta_mail)'
	. ' (words "count mail") (desc "inbox totals") (group :comms)'
	. ' (surfaces :guide) (does (app "email" "count")))';
my $gamma_source = '(define-capability (gamma_mail_voice)'
	. ' (words "read mail aloud") (desc "speak the inbox") (group :comms)'
	. ' (surfaces :guide :voice) (does (app "email" "count")))';

# ---- merge writes a small marker, not an N-row manifest --------------------
{
	reset_world();
	my $one = add_row($alpha_source, status => 'approved',
		words => 'lower the volume', desc => 'make it quiet');
	my $merged = subs::agent_tool_merge($one->{'uuid'});
	ok($merged->{'ok'}, 'a definition merges') or diag explain $merged;

	my $doc = marker_doc();
	is(ref $doc, 'HASH', 'the setting is an object');
	is($doc->{'schema'}, 2, 'it is a schema-2 marker');
	ok(length($doc->{'version'} // ''), 'it has a version');
	ok(defined $doc->{'updated'}, 'and an updated stamp');
	is(scalar @{ ref $doc->{'rows'} eq 'ARRAY' ? $doc->{'rows'} : [] }, 0,
		'the marker carries no rows');
	unlike(marker_raw() // '', qr/"compiled"\s*:/, 'no compiled bundle in the setting');
	unlike(marker_raw() // '', qr/"source"\s*:/, 'and no source');

	my $table = subs::agent_tool_get($one->{'uuid'});
	is($table->{'status'}, 'merged', 'the table row is merged');
	ok(ref $table->{'spec'} eq 'HASH' && ref $table->{'spec'}{'compiled'} eq 'HASH'
		&& length($table->{'spec'}{'source'} // ''),
		'and still holds the full source and compiled bundle');

	my $snapshot = subs::jawncode_index_snapshot();
	my ($srow) = grep { ($_->{'name'} // '') eq 'alpha_volume' } @{ $snapshot->{'rows'} };
	ok($srow && !exists $srow->{'compiled'}, 'the snapshot still names the definition with no bundle');
}

# ---- a peer's merged row with no manifest row appears ----------------------
{
	reset_world();
	add_row($beta_source, status => 'merged', words => 'count mail', desc => 'inbox totals');
	# No setting at all: the row arrived with the table, not the sync rail.
	my $snapshot = subs::jawncode_index_snapshot();
	my ($row) = grep { ($_->{'name'} // '') eq 'beta_mail' } @{ $snapshot->{'rows'} };
	ok($row, 'a table-only merged row appears in the snapshot');
	ok(!exists $row->{'compiled'}, 'and carries no compiled bundle');

	my $hits = subs::jawncode_index_search([ 'count', 'mail' ]);
	ok(scalar(grep { ($_->{'name'} // '') eq 'beta_mail' } @{$hits}),
		'and search finds it');
	my $full = subs::jawncode_index_get('beta_mail');
	ok($full && ref $full->{'compiled'} eq 'HASH' && length($full->{'source'} // ''),
		'and the cold get still returns the bundle');
}

# ---- disable removes the name from the derived index ----------------------
{
	reset_world();
	my $row = add_row($alpha_source, status => 'merged',
		words => 'lower the volume', desc => 'make it quiet');
	subs::jawncode_index_refresh(full => 1);
	ok(scalar(grep { ($_->{'name'} // '') eq 'alpha_volume' } @INDEX), 'the index holds the name');

	my $disabled = subs::agent_tool_disable($row->{'uuid'});
	ok($disabled->{'ok'}, 'a person disables the definition');
	my $refresh = subs::jawncode_index_refresh();
	ok(($refresh->{'removed'} || 0) >= 1, 'the refresh removes the disabled name');
	ok(!scalar(grep { ($_->{'name'} // '') eq 'alpha_volume' } @INDEX), 'the name left the index');

	my $snapshot = subs::jawncode_index_snapshot();
	ok(!scalar(grep { ($_->{'name'} // '') eq 'alpha_volume' } @{ $snapshot->{'rows'} }),
		'and the snapshot no longer offers it');
}

# ---- an incremental refresh decodes only changed rows ---------------------
{
	reset_world();
	my $a = add_row($alpha_source, status => 'merged', words => 'lower', desc => 'quiet');
	my $b = add_row($beta_source, status => 'merged', words => 'count', desc => 'inbox');
	my $first = subs::jawncode_index_refresh(full => 1);
	is($first->{'changed'}, 2, 'a full build indexes both rows');
	my $watermark = $first->{'watermark'};
	ok(defined $watermark && length $watermark, 'the build records a watermark');

	$b->{'updated_at'} = $watermark . '9';   # newer than the recorded watermark
	my $second = subs::jawncode_index_refresh();
	is($second->{'scanned'}, 2, 'both rows are read in one pass');
	is($second->{'changed'}, 1, 'only the changed row is decoded and upserted');

	my $third = subs::jawncode_index_refresh();
	is($third->{'changed'}, 0, 'a repeat with nothing new writes nothing');
}

# ---- a schema mismatch rebuilds ------------------------------------------
{
	reset_world();
	my $a = add_row($alpha_source, status => 'merged', words => 'lower', desc => 'quiet');
	my $b = add_row($beta_source, status => 'merged', words => 'count', desc => 'inbox');
	subs::jawncode_index_refresh(full => 1);
	is(scalar @INDEX, 2, 'two rows are indexed');
	$META[0]{'schema_version'} = 0;

	my $rebuilt = subs::jawncode_index_refresh();
	is($rebuilt->{'schema_version'},
		($META[0]{'schema_version'} // -1), 'the meta records the current schema again');
	is($rebuilt->{'changed'}, 2, 'a stale schema forces a full rebuild');
	is(scalar @INDEX, 2, 'and the index is intact');
}

# ---- an old full-bundle manifest still reads -----------------------------
{
	reset_world();
	my $valid = subs::agent_tool_definition_validate($alpha_source);
	$SETTINGS{ setting_key('agent_definitions') } = encode_json([ {
		name      => 'alpha_volume',
		source    => $valid->{'source'},
		compiled  => $valid->{'compiled'},
		spec_hash => $valid->{'hash'},
		words     => 'lower the volume',
		desc      => 'make it quiet',
	} ]);

	my $snapshot = subs::jawncode_index_snapshot();
	my ($row) = grep { ($_->{'name'} // '') eq 'alpha_volume' } @{ $snapshot->{'rows'} };
	ok($row, 'an old array-of-bundles setting still reads into the snapshot');
	ok(ref $row->{'surfaces'} eq 'ARRAY' && (grep { $_ eq 'voice' } @{ $row->{'surfaces'} }),
		'its bundle folds into compact surfaces');
	ok(!exists $row->{'compiled'}, 'and the snapshot carries no bundle');
	like($snapshot->{'version'}, qr/^legacy:/, 'the old setting still has a derived version');

	my ($active) = grep { ($_->{'name'} // '') eq 'alpha_volume' }
		@{ subs::agent_tool_active_definitions() };
	ok($active && ref $active->{'compiled'} eq 'HASH' && length($active->{'source'} // ''),
		'agent_tool_active_definitions still returns the full bundle');
}

# ---- status counts describe the lag --------------------------------------
{
	reset_world();
	add_row($alpha_source, status => 'merged', words => 'lower', desc => 'quiet');
	add_row($beta_source, status => 'merged', words => 'count', desc => 'inbox');
	subs::jawncode_index_refresh(full => 1);

	my $current = subs::jawncode_index_status();
	is($current->{'table_rows'}, 2, 'status counts two active definitions');
	is($current->{'indexed_rows'}, 2, 'and two indexed rows');
	is($current->{'manifest_rows'}, 0, 'the marker names no rows');
	is($current->{'stale'}, 0, 'the index is current');

	add_row($gamma_source, status => 'merged', words => 'read mail', desc => 'speak');
	my $lagging = subs::jawncode_index_status();
	is($lagging->{'table_rows'}, 3, 'a peer row raises the table count');
	is($lagging->{'indexed_rows'}, 2, 'the index has not caught up');
	is($lagging->{'stale'}, 1, 'status reports the lag');

	my $caught = subs::jawncode_index_status({ refresh => 1 });
	is($caught->{'indexed_rows'}, 3, 'refresh catches the index up');
	is($caught->{'stale'}, 0, 'and it is current again');
}

# ---- the local tables never sync or back up ------------------------------
{
	my %forbidden = map { $_ => 1 } @{ $gb::forbidden->{'tables'} || [] };
	ok($forbidden{'jawncode_index'}, 'jawncode_index is forbidden to sync');
	ok($forbidden{'jawncode_index_meta'}, 'jawncode_index_meta is forbidden to sync');

	# sync_table_list only offers tables with server_time; these have it, so
	# only the forbidden list keeps them off the rail.
	$subs::sync_table_cache = undef;
	my @sync = eval { @{ subs::sync_table_list() || [] } };
	my %sync = map { $_ => 1 } @sync;
	ok(!$sync{'jawncode_index'}, 'sync_table_list excludes jawncode_index');
	ok(!$sync{'jawncode_index_meta'}, 'sync_table_list excludes jawncode_index_meta');
}

done_testing();
