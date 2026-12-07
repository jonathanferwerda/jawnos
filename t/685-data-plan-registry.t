# tests-for: lib/JawnOS/Domain/DataPlanRegistry.pm perl/help.pl lib/JawnOS/Domain/Loader.pm
# covers:    The data-plan registry's matcher, planner and formatters, and the
#            planner seam that consults an approved rule before a built-in. A
#            rule is closed data: it is validated against the catalog and the
#            typed query builder, matched on whole phrases with a required-slot
#            gate, ordered by specificity/priority/confidence with a conflict
#            refusal, and resolved into the same shape a built-in returns. The
#            validation, app/vendor/period/quoted/after slots, expiry/disable
#            skipping, the rule cap, hash stability and the unchanged built-in
#            fallback are all pinned here. No rule, setting or database row is
#            real: every seam is stubbed.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require JawnOS::Domain::Loader;
require './perl/help.pl';

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

# Load every module before a local stub replaces its sub: a later require would
# recompile the definition over the stub.
subs::preload($_) for qw(
	data_plan_rule_validate data_plan_rule_hash data_plan_rules_active
	data_plan_rule_match data_plan_rule_plan data_plan_format
	data_catalog_table data_query_sql
	setting_grabber db_select rightNow period_bounds
	appointment_names unformat_name clock_zone_house clock_zone_text
);

# ---- the seams --------------------------------------------------------------
# Nothing here opens a database, reads a live setting, or calls a model.

package FakeRows;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
package main;

my $NOW = ts(2026, 12, 6, 12, 0, 0);
my %SETTINGS;
my @PLAN_ROWS;
my $seq = 0;

{
	local *subs::rightNow = sub { return $NOW };
	local *subs::setting_grabber = sub {
		my ($settings) = @_;
		my $key = join("\0", $settings->{'app'} // '', $settings->{'setting'} // '', $settings->{'device'} // '');
		return $SETTINGS{$key};
	};
	local *subs::db_select = sub { return FakeRows->new(\@PLAN_ROWS) };
	# 2026-01-01T00:00:00Z and the day after; only the running-year path needs it.
	local *subs::period_bounds = sub {
		my ($unit, $now, $week_start) = @_;
		my $begin = ts(2026, 1, 1, 0, 0, 0);
		return ($begin, $begin + 366 * 86_400_000);
	};
	local *subs::appointment_names = sub {
		return {
			cigarettes => { app => 'cigarettes' },
			dinner     => { app => 'dinner' },
			'email test' => { app => 'email test' },
		};
	};
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9_]//g;
		return $s;
	};
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::clock_zone_text = sub {
		my ($ms, $zone, $fmt) = @_;
		my @t = gmtime(int($ms / 1000));
		return sprintf('%04d', $t[5] + 1900) if $fmt eq '%Y';
		return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]) if $fmt eq '%Y-%m-%d';
		return sprintf('%02d:%02d', $t[2], $t[1]) if $fmt eq '%I:%M %p';
		return sprintf('%04d-%02d-%02d %02d:%02d:%02d',
			$t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]);
	};

	# The catalog and the typed builder, checked exactly as the validator uses
	# them: identifiers are the catalog's and the plan builds (never runs).
	local *subs::data_catalog_table = sub {
		my ($table) = @_;
		return undef unless defined $table && $table eq 'appointments';
		return {
			name    => 'appointments',
			columns => [ map { { name => $_ } } qw(app timestamp stop_timestamp) ],
		};
	};
	local *subs::data_query_sql = sub {
		my ($plan) = @_;
		return { ok => 0, error => 'unknown table' }
			unless ref $plan eq 'HASH' && ($plan->{'table'} // '') eq 'appointments';
		my %column = map { $_ => 1 } qw(app timestamp stop_timestamp);
		my %op = map { $_ => 1 } qw(= != < <= > >= in like not_like);
		for my $filter ( @{ $plan->{'filters'} || [] } ) {
			return { ok => 0, error => 'unknown column' }
				unless $column{ $filter->{'column'} // '' };
			return { ok => 0, error => 'unknown op' }
				unless $op{ $filter->{'op'} // '' };
		}
		if (ref $plan->{'range'} eq 'HASH') {
			return { ok => 0, error => 'unknown column' }
				unless $column{ $plan->{'range'}{'column'} // '' };
		}
		return { ok => 1 };
	};

	sub specs_key { return "__president\0data_plan_rules\0all" }
	sub set_specs {
		my (@specs) = @_;
		$SETTINGS{ specs_key() } = encode_json(\@specs);
	}
	sub set_entries {
		my (@entries) = @_;
		$SETTINGS{ specs_key() } = encode_json(\@entries);
	}
	sub clear_rules { $SETTINGS{ specs_key() } = '[]' }

	# A valid rule, with the caller's overrides. The validator returns the
	# canonical spec, which is what the live setting holds.
	sub build_spec {
		my (%over) = @_;
		my %rule = (
			name       => 'rule_' . (++$seq),
			words      => [ 'a test phrase' ],
			pattern    => { all => ['spend'] },
			kind       => 'action',
			action     => { action => 'money', mode => 'spend', period => 'this_year' },
			format     => 'money_speech',
			examples   => [ { question => 'how much did i spend this year', expect => { action => 'money' } } ],
			priority   => 50,
			confidence => 0.9,
			read_only  => 1,
			%over,
		);
		my $valid = subs::data_plan_rule_validate(\%rule);
		die 'invalid test rule: ' . ($valid->{'error'} // '?') unless $valid->{'ok'};
		return $valid->{'spec'};
	}

	# ---- canonical form ----------------------------------------------------
	my $h1 = subs::data_plan_rule_hash({ b => 'two', a => 'one' });
	my $h2 = subs::data_plan_rule_hash({ a => 'one', b => 'two' });
	is( $h1, $h2, 'the rule hash is canonical (sorted keys)' );
	like( $h1, qr/^[0-9a-f]{64}$/, 'the rule hash is lowercase hex SHA-256' );

	my $base = {
		name       => 'stable_one',
		words      => [ 'in the last year' ],
		pattern    => { all => ['spend'] },
		kind       => 'action',
		action     => { action => 'money', mode => 'spend', period => 'trailing_year' },
		format     => 'money_speech',
		examples   => [ { question => 'spend this year', expect => { period => 'trailing_year' } } ],
		priority   => 50,
		confidence => 0.9,
		read_only  => 1,
	};
	my $v1 = subs::data_plan_rule_validate($base);
	my $v2 = subs::data_plan_rule_validate({
		read_only  => 1,
		confidence => 0.9,
		priority   => 50,
		examples   => [ { expect => { period => 'trailing_year' }, question => 'spend this year' } ],
		format     => 'money_speech',
		action     => { period => 'trailing_year', mode => 'spend', action => 'money' },
		kind       => 'action',
		pattern    => { all => ['spend'] },
		words      => [ 'in the last year' ],
		name       => 'stable_one',
	});
	ok( $v1->{'ok'} && $v2->{'ok'}, 'the same rule validates from two key orders' );
	is( $v1->{'hash'}, $v2->{'hash'}, 'the validator hash does not depend on key order' );
	is( $v1->{'hash'}, subs::data_plan_rule_hash($v1->{'spec'}),
		'the hash is the canonical hash of the cleaned spec' );

	# ---- validation refusals -----------------------------------------------
	sub refused {
		my ($rule, $error) = @_;
		my $got = subs::data_plan_rule_validate($rule);
		ok( !$got->{'ok'}, "refused: $error" );
		is( $got->{'error'}, $error, "the reason is $error" );
	}

	refused( { %{$base}, name => 'Bad Name' }, 'bad_name' );
	refused( { %{$base}, pattern => { all => 'spend' } }, 'bad_pattern:all' );
	refused( { %{$base}, pattern => { all => [], any => [] } }, 'empty_pattern' );
	refused( { %{$base}, examples => [] }, 'bad_examples' );
	my $no_examples = { %{$base} };
	delete $no_examples->{'examples'};
	refused( $no_examples, 'bad_examples' );
	refused( { %{$base}, read_only => 0 }, 'not_read_only' );
	refused( { %{$base}, evil => 1 }, 'unknown_rule_key:evil' );
	refused( { %{$base}, format => 'poem' }, 'bad_format' );
	refused( { %{$base}, action => { action => 'delete', mode => 'spend', period => 'this_year' } }, 'bad_action' );
	refused( { %{$base}, action => { action => 'money', mode => 'deposit', period => 'this_year' } }, 'bad_action_mode' );
	refused( { %{$base}, action => { action => 'money', mode => 'spend', period => 'all_time' } }, 'bad_action_period' );
	refused( {
		%{$base},
		pattern => { all => ['count'], slots => { app => { from => 'sometime' } } },
		kind    => 'data',
		data    => { table => 'appointments', metric => 'count' },
	}, 'bad_slot_from:app' );

	my %data_base = (
		name       => 'count_apps',
		words      => [ 'how many this year' ],
		pattern    => {
			all  => ['how many'],
			any  => ['this year'],
			slots => { app => { type => 'string', required => 1, from => 'app' } },
		},
		kind       => 'data',
		data       => {
			table   => 'appointments',
			metric  => 'count',
			filters => [ { column => 'app', op => '=', value => { slot => 'app' } } ],
			range   => { column => 'timestamp', from => { period => 'this_year' }, to => 'now' },
		},
		format     => 'count',
		examples   => [ { question => 'how many cigarettes this year', expect => { metric => 'count' } } ],
		priority   => 40,
		confidence => 0.9,
		read_only  => 1,
	);
	refused( { %data_base, data => { %{ $data_base{'data'} }, table => 'nope' } }, 'unknown_table:nope' );
	refused( {
		%data_base,
		data => {
			%{ $data_base{'data'} },
			filters => [ { column => 'nope', op => '=', value => { slot => 'app' } } ],
		},
	}, 'data_build_failed: unknown column' );
	refused( {
		%data_base,
		data => {
			%{ $data_base{'data'} },
			filters => [ { column => 'app', op => 'exec', value => { slot => 'app' } } ],
		},
	}, 'data_build_failed: unknown op' );

	my $valid_data = subs::data_plan_rule_validate(\%data_base);
	ok( $valid_data->{'ok'}, 'a data rule over a catalogued table validates' );

	# ---- the matcher: phrases, slots, ordering ------------------------------
	my $spend_spec = build_spec(
		name    => 'spend_trailing_year',
		words   => [ 'in the last year', 'over the past twelve months' ],
		pattern => {
			all   => ['spend'],
			any   => [
				'in the last year', 'over the last year', 'in the past year',
				'over the past year', 'in the last 12 months', 'last 12 months',
				'the past year', 'past year', 'trailing year',
				'over the past twelve months',
			],
			none  => ['not'],
			slots => { vendor => { type => 'string', required => 0, from => 'vendor' } },
		},
		kind   => 'action',
		action => {
			action => 'money', mode => 'spend', period => 'trailing_year',
			vendor => { slot => 'vendor' },
		},
		examples => [ { question => 'how much did i spend on cigarettes in the last year', expect => { vendor => 'cigarettes' } } ],
		priority => 60,
		confidence => 0.92,
	);
	set_specs($spend_spec);

	my $match = subs::data_plan_rule_match('how much did I spend on cigarettes in the last year');
	ok( ref $match eq 'HASH' && ref $match->{'rule'} eq 'HASH', 'the trailing-year rule matches' );
	is( $match->{'specificity'}, 2, 'specificity counts the all and any hits' );
	is( $match->{'priority'}, 60, 'the winner carries its priority' );

	my $plan = subs::data_plan_rule_plan('how much did I spend on cigarettes in the last year');
	is_deeply(
		$plan,
		{ action => 'money', params => { mode => 'spend', period => 'trailing_year', vendor => 'cigarettes' }, confidence => 0.92, rule => 'spend_trailing_year' },
		'the vendor slot is extracted after the period phrase is stripped',
	);

	# the whole planner seam: money_spend_plan answers the rule first
	my $money = help::money_spend_plan('how much did I spend on cigarettes in the last year');
	is_deeply(
		$money,
		{ action => 'money', params => { mode => 'spend', period => 'trailing_year', vendor => 'cigarettes' }, rule => 'spend_trailing_year' },
		'money_spend_plan returns the approved action with no model',
	);

	# a phrase only the rule knows (the built-ins do not read "past twelve months")
	my $new = help::money_spend_plan('how much did I spend on cigarettes over the past twelve months');
	is_deeply(
		$new,
		{ action => 'money', params => { mode => 'spend', period => 'trailing_year', vendor => 'cigarettes' }, rule => 'spend_trailing_year' },
		'a new phrase over known data answers from the rule',
	);

	# none vetoes
	ok( !defined subs::data_plan_rule_match('I did not spend on tea last year'),
		'a none phrase vetoes the rule even when all/any hit' );

	# A trailing-year rule must not fire on a bare "last year": that phrase is
	# the calendar year, and the rule's `any` must carry the full disambiguating
	# words ("in the last year", not "last year").
	ok( !defined subs::data_plan_rule_match('how much did I spend on cigarettes last year'),
		'a trailing-year rule does not fire on a bare last year' );
	my $calendar = help::money_spend_plan('how much did I spend on cigarettes last year');
	is(
		(ref $calendar eq 'HASH' ? $calendar->{'params'}{'period'} : undef),
		'last_year',
		'the built-in calendar year still answers a bare last year',
	);

	# data rule, app slot, period range
	my $data_spec = build_spec(%data_base);
	set_specs($data_spec);
	my $dmatch = subs::data_plan_rule_match('how many cigarettes this year');
	ok( ref $dmatch eq 'HASH' && ($dmatch->{'rule'}{'name'} // '') eq 'count_apps',
		'the appointments rule matches and extracts its app' );
	my $dplan = subs::data_plan_rule_plan('how many cigarettes this year');
	is( $dplan->{'confidence'}, 0.9, 'the data plan carries the rule confidence' );
	is( $dplan->{'plan'}{'table'}, 'appointments', 'the plan names the catalogued table' );
	is( $dplan->{'plan'}{'metric'}, 'count', 'and the count metric' );
	is_deeply( $dplan->{'plan'}{'filters'},
		[ { column => 'app', op => '=', value => 'cigarettes' } ],
		'the app slot becomes the filter value' );
	is( $dplan->{'plan'}{'range'}{'from'}, ts(2026, 1, 1, 0, 0, 0),
		'the symbolic this_year start resolves to an epoch-ms bound' );
	is( $dplan->{'plan'}{'range'}{'to'}, $NOW, 'the literal now resolves to the current instant' );

	my $said = help::data_plan_question('how many cigarettes this year');
	is_deeply(
		$said,
		$dplan,
		'data_plan_question returns the approved data rule before the built-ins',
	);

	# a required slot that cannot be extracted skips the rule
	ok( !defined subs::data_plan_rule_match('how many this year'),
		'a rule whose required app slot is missing does not match' );

	# quoted slot, after: slot and period slot, directly from the evaluator
	my $norm_spend = subs::_data_plan_rule_normalize_text('spend on "blue widgets" this year');
	my $quoted_rule = build_spec(
		pattern => {
			all   => ['spend'],
			any   => ['this year'],
			slots => { vendor => { from => 'quoted', required => 1 } },
		},
		action => {
			action => 'money', mode => 'spend', period => 'this_year',
			vendor => { slot => 'vendor' },
		},
	);
	my $qeval = subs::_data_plan_rule_evaluate($quoted_rule, $norm_spend, 'spend on "blue widgets" this year');
	is( $qeval->{'slots'}{'vendor'}, 'blue widgets', 'the quoted slot takes the quoted span' );

	my $after_rule = build_spec(
		pattern => {
			all   => ['spend'],
			any   => ['this year'],
			slots => { vendor => { from => 'after:on', required => 0 } },
		},
		action => {
			action => 'money', mode => 'spend', period => 'this_year',
			vendor => { slot => 'vendor' },
		},
	);
	my $norm_after = subs::_data_plan_rule_normalize_text('how much did i spend on tea this year');
	my $aeval = subs::_data_plan_rule_evaluate($after_rule, $norm_after, 'how much did i spend on tea this year');
	is( $aeval->{'slots'}{'vendor'}, 'tea', 'the after:on slot takes the words after it' );

	my $period_rule = build_spec(
		pattern => { all => ['spend'], slots => { when => { from => 'period', required => 0 } } },
		action  => { action => 'money', mode => 'spend', period => 'this_year' },
	);
	my $norm_period = subs::_data_plan_rule_normalize_text('how much did i spend last month');
	my $peval = subs::_data_plan_rule_evaluate($period_rule, $norm_period, 'how much did i spend last month');
	is( $peval->{'slots'}{'when'}, 'last_month', 'the period slot names the period the question used' );

	# ---- ordering: specificity, then priority, then confidence -------------
	my $broad = build_spec(
		name     => 'broad_spend',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 100,
		confidence => 0.99,
	);
	my $narrow = build_spec(
		name     => 'narrow_spend_tea',
		pattern  => { all => ['spend', 'tea'], any => ['last year'] },
		priority => 1,
		confidence => 0.5,
	);
	set_specs($broad, $narrow);
	my $winner = subs::data_plan_rule_match('how much did i spend on tea last year');
	is( $winner->{'rule'}{'name'}, 'narrow_spend_tea',
		'more specific wins over a higher priority' );

	my $low = build_spec(
		name     => 'low_priority',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 10,
		confidence => 0.99,
	);
	my $high = build_spec(
		name     => 'high_priority',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 90,
		confidence => 0.5,
	);
	set_specs($low, $high);
	is( subs::data_plan_rule_match('how much did i spend last year')->{'rule'}{'name'},
		'high_priority', 'priority breaks a specificity tie' );

	my $shy = build_spec(
		name     => 'shy_confidence',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 50,
		confidence => 0.5,
	);
	my $bold = build_spec(
		name     => 'bold_confidence',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 50,
		confidence => 0.95,
	);
	set_specs($shy, $bold);
	is( subs::data_plan_rule_match('how much did i spend last year')->{'rule'}{'name'},
		'bold_confidence', 'confidence breaks a specificity/priority tie' );

	my $tie_a = build_spec(
		name     => 'tie_a',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 50,
		confidence => 0.9,
	);
	my $tie_b = build_spec(
		name     => 'tie_b',
		pattern  => { all => ['spend'], any => ['last year'] },
		priority => 50,
		confidence => 0.9,
	);
	set_specs($tie_a, $tie_b);
	my $tied = subs::data_plan_rule_match('how much did i spend last year');
	ok( ref $tied eq 'HASH' && ref $tied->{'conflict'} eq 'ARRAY' && @{ $tied->{'conflict'} } == 2,
		'two rules tied on specificity, priority and confidence are a conflict' );
	is_deeply( [ map { $_->{'name'} } @{ $tied->{'conflict'} } ], [ 'tie_a', 'tie_b' ],
		'the conflict list is sorted by name' );
	ok( !defined subs::data_plan_rule_plan('how much did i spend last year'),
		'the planner returns undef on a conflict so the built-in/model handles the turn' );

	# ---- expiry, disable, cap ----------------------------------------------
	my $expired = build_spec(
		name         => 'expired_rule',
		pattern      => { all => ['spend'], any => ['last year'] },
		review_after => 1,
	);
	set_specs($expired);
	ok( !defined subs::data_plan_rule_match('how much did i spend last year'),
		'an expired rule is skipped' );

	my $disabled = build_spec(
		name    => 'disabled_rule',
		pattern => { all => ['spend'], any => ['last year'] },
	);
	set_entries({ %{$disabled}, disabled => 1 });
	ok( !defined subs::data_plan_rule_match('how much did i spend last year'),
		'a disabled rule is skipped' );

	my @many = map {
		build_spec(
			name    => 'cap_' . $_,
			pattern => { all => ['spend'], any => ['last year'] },
			priority => 50,
		)
	} ( 1 .. 205 );
	set_specs(@many);
	my $active = subs::data_plan_rules_active();
	is( scalar @{$active}, 200, 'the live list is capped at 200 rules' );

	# ---- formatters --------------------------------------------------------
	is_deeply( subs::data_plan_format('count', 422), { say => '422', final => 1 }, 'count speaks the number' );
	is_deeply( subs::data_plan_format('money_speech', 1234.5),
		{ say => '$1,234.50', final => 1 }, 'money_speech formats dollars' );
	is_deeply( subs::data_plan_format('money_speech', 0),
		{ say => '$0.00', final => 1 }, 'zero dollars is still a money answer' );
	is_deeply( subs::data_plan_format('date', ts(2026, 3, 8, 12, 0, 0)),
		{ say => '2026-03-08', final => 1 }, 'date formats an epoch as a date' );
	is_deeply( subs::data_plan_format('time_of_day', ts(2026, 3, 8, 18, 1, 0)),
		{ say => '18:01', final => 1 }, 'time_of_day formats an epoch as a clock time' );
	is_deeply( subs::data_plan_format('rows', [ { app => 'cigarettes' }, { app => 'dinner' } ]),
		{ say => 'cigarettes, dinner', final => 1 }, 'rows speaks a short list' );
	ok( !defined subs::data_plan_format('poem', 1), 'an unknown format returns undef' );
	{
		local *subs::duration_sayer = sub { return undef };
		is_deeply( subs::data_plan_format('duration', 5_400_000),
			{ say => '1h 30m', final => 1 }, 'duration falls back to Xh Ym' );
	}
	my $spoken_duration = subs::data_plan_format('duration', 5_400_000);
	ok( ref $spoken_duration eq 'HASH' && defined $spoken_duration->{'say'}
		&& length $spoken_duration->{'say'} && $spoken_duration->{'final'},
		'duration uses the house sayer when it is available' );

	# ---- symbolic bounds ----------------------------------------------------
	{
		my $plan = {
			table => 'appointments', metric => 'count',
			range => { column => 'timestamp', from => 'this year', to => 'now' },
		};
		my $resolved = subs::data_plan_resolve_bounds($plan);
		is($resolved->{'range'}{'to'}, $NOW, 'now resolves to the current instant');
		is($resolved->{'range'}{'from'}, ts(2026, 1, 1, 0, 0, 0),
			'a this-year phrase resolves to its opening instant');
		is($plan->{'range'}{'to'}, 'now', 'the caller\'s plan is not mutated');

		my $period = subs::data_plan_resolve_bounds({
			range => { column => 'timestamp', from => { period => 'this_year' }, to => 'now' },
		});
		is($period->{'range'}{'from'}, ts(2026, 1, 1, 0, 0, 0),
			'a { period } bound resolves');
		my $iso = subs::data_plan_resolve_bounds({
			range => { column => 'timestamp', from => '2026-01-01', to => '2026-02-01' },
		});
		is($iso->{'range'}{'from'}, '2026-01-01', 'an ISO date passes through');
		my $christmas = subs::data_plan_resolve_bounds({
			range => { column => 'timestamp', from => 'since last christmas', to => 'now' },
		});
		ok(defined $christmas->{'range'}{'from'}
			&& $christmas->{'range'}{'from'} =~ /^(?:\d{10,}|\d{4}-\d{2}-\d{2})$/,
			'a since-anchor phrase resolves to a date or instant');
	}

	# ---- review TTL ---------------------------------------------------------
	{
		my $soon = build_spec(%data_base,
			name => 'soon_rule', review_after => $NOW + 3 * 86_400_000);
		my $expired = build_spec(%data_base,
			name => 'expired_rule', review_after => $NOW - 3 * 86_400_000);
		my $later = build_spec(%data_base,
			name => 'later_rule', review_after => $NOW + 90 * 86_400_000);
		set_specs($soon, $expired, $later);
		my $review = subs::data_plan_rules_review(14);
		my %by_name = map { ($_->{'name'} // '') => $_ } @{$review};
		ok($by_name{'soon_rule'}, 'a rule due within 14 days is in the review list');
		ok($by_name{'expired_rule'} && $by_name{'expired_rule'}{'expired'},
			'an expired rule is listed as expired');
		ok(!$by_name{'later_rule'}, 'a rule due later is not prompted yet');
	}

	# ---- no rule: the built-in is byte-for-byte unchanged ------------------
	clear_rules();
	my $builtin = help::money_spend_plan('how much did I spend on cigarettes this year');
	is_deeply(
		$builtin,
		{ action => 'money', params => { mode => 'spend', period => 'this_year', app => 'cigarettes' } },
		'with no rule the built-in money planner still answers, resolving the noun as an app',
	);
	ok( !defined help::data_plan_question('what time is it'),
		'with no rule a question the planner cannot read still returns undef' );
}

done_testing();
