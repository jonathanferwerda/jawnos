# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Loader.pm perl/hooks.pl docs/jawncode-index.md
# covers:    Stage 1 of the jawncode index. The synced agent_definitions setting
#            is a compact manifest (version/updated/compact rows) with no source
#            and no compiled bundle; the old array-of-bundles shape still reads;
#            the agent_tools row keeps the full spec; a merge and a disable each
#            move the version; and the read-only index snapshot/search/get API
#            serves the prompt without decoding a bundle while the cold get path
#            still returns source and compiled. Fixtures only.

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
		_agent_tool_manifest_doc setting_grabber setting_setter db_update db_insert db_delete db_query rightNow
		jawn_version capability_lang_hash
	);

# ---- an in-memory table and settings store ----------------------------------
my (@ROWS, %SETTINGS);
my $uuid_seq = 0;
my $clock    = 1000;

sub setting_key {
	my ($setting) = @_;
	return join("\0", '__president', $setting, 'all');
}

local *subs::_agent_tool_rows = sub {
	my ($table, $params) = @_;
	return [] unless ($table // '') eq 'agent_tools';
	$params ||= {};
	my @out;
	for my $row (@ROWS) {
		my $match = 1;
		for my $key ( sort keys %{$params} ) {
			my $want = $params->{$key};
			if (defined $want) {
				$match = 0 unless defined $row->{$key} && $row->{$key} eq $want;
			}
			else {
				$match = 0 if defined $row->{$key};
			}
			last unless $match;
		}
		push @out, { %{$row} } if $match;
	}
	return \@out;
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

local *subs::db_update = sub {
	my ($table, $data, $where) = @_;
	return 0 unless ($table // '') eq 'agent_tools' && ref $data eq 'HASH' && ref $where eq 'HASH';
	for my $row (@ROWS) {
		next unless ($row->{'uuid'} // '') eq ($where->{'uuid'} // '');
		$row->{$_} = $data->{$_} for keys %{$data};
	}
	return 1;
};

# The local index is not the subject of this test: its tables are absent in the
# mock world, so the snapshot is expected to fall back to the table. The writes
# the index would make are no-ops, and the aggregate freshness query is answered
# from the in-memory rows by _agent_tool_rows.
local *subs::db_insert = sub { return 1 };
local *subs::db_delete = sub { return 1 };
local *subs::db_query  = sub { return undef };

local *subs::rightNow    = sub { return ++$clock };
local *subs::jawn_version = sub { return '9.9.9' };

sub reset_world {
	@ROWS = ();
	%SETTINGS = ();
	subs::agent_tool_active_cache_clear();
	return 1;
}

# A merged definition row, with the full spec in the table and nothing in the
# setting. The source is compiled by the real validator.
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
		updated_at => ++$clock,
		note       => '',
	};
	push @ROWS, $row;
	return $row;
}

sub manifest_raw { return $SETTINGS{ setting_key('agent_definitions') } }
sub manifest_doc { return decode_json(manifest_raw() // '{}') }

# ---- fixtures ---------------------------------------------------------------
my $volume_source = '(define-capability (volume)'
	. ' (words "the loudness") (desc "audio level") (group :media)'
	. ' (surfaces :guide) (does (say "ok")))';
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

# ---- the old setting shape still reads --------------------------------------
{
	reset_world();
	my $valid = subs::agent_tool_definition_validate($alpha_source);
	my $old = [ {
		name      => 'alpha_volume',
		source    => $valid->{'source'},
		compiled  => $valid->{'compiled'},
		spec_hash => $valid->{'hash'},
		words     => 'old words',
		desc      => 'old desc',
	} ];
	$SETTINGS{ setting_key('agent_definitions') } = encode_json($old);

	my ($alpha) = grep { ($_->{'name'} // '') eq 'alpha_volume' }
		@{ subs::agent_tool_active_definitions() };
	ok($alpha && ref $alpha->{'compiled'} eq 'HASH',
		'an old array-of-bundles setting still yields an active definition');
	is($alpha->{'words'}, 'old words', 'the old entry keeps its own words');

	my $snapshot = subs::jawncode_index_snapshot();
	like($snapshot->{'version'}, qr/^legacy:/, 'an old setting has a derived version');
	my ($row) = grep { ($_->{'name'} // '') eq 'alpha_volume' } @{ $snapshot->{'rows'} };
	ok($row && ref $row->{'surfaces'} eq 'ARRAY'
		&& (grep { $_ eq 'voice' } @{ $row->{'surfaces'} }),
		'the old bundle folds into compact surfaces');
	ok(!exists $row->{'compiled'}, 'the snapshot carries no compiled bundle');
}

# ---- a merge writes a small marker, and the table stays the source ---------
{
	reset_world();
	my $one = add_row($alpha_source, status => 'approved',
		words => 'lower the volume', desc => 'make it quiet');
	my $merged = subs::agent_tool_merge($one->{'uuid'});
	ok($merged->{'ok'}, 'a definition merges') or diag explain $merged;

	my $raw = manifest_raw();
	my $doc = decode_json($raw // '{}');
	is(ref $doc, 'HASH', 'the setting is a marker object');
	is($doc->{'schema'}, 2, 'it is a schema-2 marker');
	ok(length($doc->{'version'} // ''), 'the marker has a version');
	ok(defined $doc->{'updated'}, 'and an updated stamp');
	is(scalar @{ ref $doc->{'rows'} eq 'ARRAY' ? $doc->{'rows'} : [] }, 0,
		'the marker carries no row list');
	unlike($raw, qr/"compiled"\s*:/, 'the setting carries no compiled bundle');
	unlike($raw, qr/"source"\s*:/, 'and no source');

	my $table = subs::agent_tool_get($one->{'uuid'});
	ok(ref $table->{'spec'} eq 'HASH' && ref $table->{'spec'}{'compiled'} eq 'HASH'
		&& length($table->{'spec'}{'source'} // ''),
		'the table row still holds the full source and compiled bundle');

	my ($active) = grep { ($_->{'name'} // '') eq 'alpha_volume' }
		@{ subs::agent_tool_active_definitions() };
	ok($active && ref $active->{'compiled'} eq 'HASH' && length($active->{'source'} // ''),
		'the active list still returns the full bundle');

	my $snapshot = subs::jawncode_index_snapshot();
	my ($srow) = grep { ($_->{'name'} // '') eq 'alpha_volume' } @{ $snapshot->{'rows'} };
	ok($srow && !exists $srow->{'compiled'}, 'the snapshot row has no compiled bundle');
	ok(ref $srow->{'surfaces'} eq 'ARRAY' && ref $srow->{'slots'} eq 'HASH',
		'and carries surfaces and slots');
	ok(length($srow->{'words'} // '') && length($srow->{'desc'} // ''),
		'and words and desc');
	is(subs::jawncode_index_snapshot(), $snapshot, 'the snapshot is cached by version');

	my $full = subs::jawncode_index_get('alpha_volume');
	ok($full && length($full->{'source'} // '') && ref $full->{'compiled'} eq 'HASH',
		'jawncode_index_get returns source and compiled');
}

# ---- the version moves on merge and disable --------------------------------
{
	reset_world();
	my $one = add_row($alpha_source, status => 'approved',
		words => 'lower the volume', desc => 'make it quiet');
	ok(subs::agent_tool_merge($one->{'uuid'})->{'ok'}, 'the first definition merges');
	my $first = manifest_doc()->{'version'};

	my $two_source = '(define-capability (merge_two)'
		. ' (words "merge two") (desc "the second merge fixture") (group :records)'
		. ' (surfaces :guide) (does (say "two")))';
	my $two = add_row($two_source, status => 'approved', words => 'merge two', desc => 'the second fixture');
	ok(subs::agent_tool_merge($two->{'uuid'})->{'ok'}, 'a second definition merges');
	isnt(manifest_doc()->{'version'}, $first, 'the merge moved the version');

	my $names = [ sort map { $_->{'name'} } @{ subs::jawncode_index_snapshot()->{'rows'} } ];
	is_deeply($names, [ 'alpha_volume', 'merge_two' ], 'both definitions are active from the table');

	my $second = manifest_doc()->{'version'};
	my $disabled = subs::agent_tool_disable($one->{'uuid'});
	ok($disabled->{'ok'}, 'a person disables the first definition');
	my $after = [ sort map { $_->{'name'} } @{ subs::jawncode_index_snapshot()->{'rows'} } ];
	is_deeply($after, ['merge_two'], 'the disabled name left the active snapshot');
	isnt(manifest_doc()->{'version'}, $second, 'the disable moved the version');
}

# ---- search: surface/app filters, exact rank, and limit --------------------
{
	reset_world();
	my %row;
	foreach my $fixture (
		[ $volume_source, 'the loudness',     'audio level' ],
		[ $alpha_source,  'lower the volume', 'make it quiet' ],
		[ $beta_source,   'count mail',       'inbox totals' ],
		[ $gamma_source,  'read mail aloud',  'speak the inbox' ],
	) {
		my $row_ref = add_row($fixture->[0], status => 'approved',
			words => $fixture->[1], desc => $fixture->[2]);
		my $merged = subs::agent_tool_merge($row_ref->{'uuid'});
		ok($merged->{'ok'}, 'merged ' . $row_ref->{'name'}) or diag explain $merged;
		$row{ $row_ref->{'name'} } = $row_ref;
	}
	is(scalar @{ subs::jawncode_index_snapshot()->{'rows'} }, 4, 'four definitions are active');

	my $volume = subs::jawncode_index_search(['volume']);
	is($volume->[0]{'name'}, 'volume', 'an exact name outranks a token match');
	my %volume_names = map { $_->{'name'} => 1 } @{$volume};
	ok($volume_names{'alpha_volume'}, 'and a word match is returned too');
	ok(!$volume_names{'beta_mail'}, 'an unrelated row is not returned');

	my $voice = subs::jawncode_index_search(['volume'], { surface => 'voice' });
	is_deeply([ map { $_->{'name'} } @{$voice} ], ['alpha_volume'],
		'the surface filter keeps only a row that declares it');

	my $mail = subs::jawncode_index_search(['mail'], { app => 'email' });
	is_deeply([ sort map { $_->{'name'} } @{$mail} ],
		[ 'beta_mail', 'gamma_mail_voice' ], 'the app filter keeps the declared app');

	my $voice_mail = subs::jawncode_index_search(['mail'], { app => 'email', surface => 'voice' });
	is_deeply([ map { $_->{'name'} } @{$voice_mail} ], ['gamma_mail_voice'],
		'surface and app compose');

	my $two = subs::jawncode_index_search([], { limit => 2 });
	is(scalar @{$two}, 2, 'limit is honored');
	my $all = subs::jawncode_index_search([]);
	is(scalar @{$all}, 4, 'no terms returns the filtered set');

	my $full = subs::jawncode_index_get('alpha_volume');
	ok($full && ref $full->{'slots'} eq 'HASH' && $full->{'slots'}{'level'},
		'get names the slot schema');
	is(subs::jawncode_index_get('no_such_definition'), undef,
		'an unknown name is a cold miss');
}

done_testing();
