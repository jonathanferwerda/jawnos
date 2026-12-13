# tests-for: lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Run.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Crypto.pm lib/JawnOS/Domain/Git.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part17.pm templates/apps/intelligence/cost_plot.html.ep
# covers:    Window spans, clock-aligned bars, the token ledger's place beside them, and the chart assembly.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use Time::Piece;
use Mojo::Template;
use File::Slurp qw(read_file write_file);
use File::Temp ();
use JawnOSTest;

# The domain layer is lazy: load the real definitions before the local *subs::
# stubs below, or a later module load would replace them.
subs::preload($_) for qw(crypto_rates_read crypto_report_currency exchange_rate);
subs::preload($_) for qw(ai_spend_since ai_spend_buckets ai_spend_roles ai_spend_minute_ms ai_spend_minute_key ai_spend_sessions ai_spend_daily_buckets ai_spend_daily_roles ai_spend_daily_since ai_balance_external_daily ai_balance_fall ai_token_price ai_balance_runway_words ai_balance_runway_at_label ai_balance_role_label ai_balance_active_html ai_balance_roles_html);
subs::preload($_) for qw(ai_ollama_balance_row ai_ollama_balance_source);
subs::preload($_) for qw(ai_code_parse ai_code_point ai_code_merge ai_code_history ai_code_seed ai_code_capture ai_code_refresh ai_code_window ai_code_buckets ai_code_chart ai_code_bars);

# The Intelligence Cost pill's "Balance drop" chart. These tests pin the five
# windows (Hour in two-minute bars, Day in hours, Week and Month in days, Year in
# months), the window arithmetic behind them, the spread of a fall across the
# bars it covers, the token ledger's place beside a bar, and the SVG the
# template draws.

my $H = 3600 * 1000;
my $M = 60 * 1000;
my $now = 1_700_000_000_000;          # 2023-11-14 22:13:20 UTC
my $aligned = $now - ($now % $H);     # the top of that hour, for clean edges

my @points = (
	{ t => $now - 48 * $H, v => 100, c => 'USD' },
	{ t => $now - 25 * $H, v => 90,  c => 'USD' },
	{ t => $now - 12 * $H, v => 80,  c => 'USD' },
	{ t => $now,           v => 70,  c => 'USD' },
);
# The same readings, moved onto the top of the hour, so the window tests that
# compare against clock-aligned bars have a sample exactly at the window's end.
my @aligned_points = map { { t => $_->{'t'} - ($now - $aligned), v => $_->{'v'}, c => $_->{'c'} } } @points;

# ---- the windows ------------------------------------------------------------
is &subs::ai_window_span_ms('1h'), $H, 'the hour window spans an hour';
is &subs::ai_window_span_ms('1d'), 24 * $H, 'the day window spans twenty-four hours';
is &subs::ai_window_span_ms('1w'), 7 * 24 * $H, 'the week window spans seven days';
is &subs::ai_window_span_ms('1m', $now), 30 * 24 * $H,
	'the month window is as long as November';
is &subs::ai_window_span_ms('1y', $now), 365 * 24 * $H, 'the year window is as long as 2023';
is &subs::ai_window_span_ms('1y', ts(2028, 6, 1, 9)), 366 * 24 * $H, 'and a leap year gains its day';
is &subs::ai_window_span_ms('nonsense', $now), 24 * $H, 'an unknown window is the day';
is &subs::ai_window_bucket_count('1h'), 30, 'the hour draws thirty two-minute bars';
is &subs::ai_window_bucket_count('1d'), 24, 'the day draws twenty-four hourly bars';
is &subs::ai_window_bucket_count('1w'), 7, 'the week draws seven daily bars';
is &subs::ai_window_bucket_count('1m', $now), 30, 'and the month one per day of November';
is &subs::ai_window_bucket_count('1m', ts(2026, 12, 3, 9)), 31, 'December has thirty-one';
is &subs::ai_window_bucket_count('1m', ts(2028, 2, 3, 9)), 29, 'a leap February has twenty-nine';
is &subs::ai_window_bucket_count('1y'), 12, 'the year draws one bar per month';

my $day = &subs::ai_balance_window(\@aligned_points, '1d', $aligned);
is scalar @{ $day->{'points'} }, 3,
	'the day window adds an interpolated point at its left edge';
is $day->{'start'}, $aligned - 23 * $H, 'the window starts where its first bar starts';
is $day->{'points'}->[0]->{'t'}, $day->{'start'},
	'and that point sits at the start of the window';
cmp_ok abs($day->{'points'}->[0]->{'v'} - (90 - 20 / 13)), '<', 0.001,
	'its value is the line between the sample before and the first inside';
is $day->{'hours'}, 23, 'the covered span runs twenty-three hours';
is $day->{'zero_at'}, $day->{'last'}->{'t'} + $day->{'runway_hours'} * $H,
	'the runway names the moment it reaches zero, from the last reading';
cmp_ok abs($day->{'change'} - (90 - 20 / 13 - 70)), '<', 0.001,
	'the change is the fall from the window start to the last sample';
cmp_ok abs($day->{'per_day'} - $day->{'change'} / 23 * 24), '<', 0.001,
	'and the pace is that change spread over a day';

my $week = &subs::ai_balance_window(\@points, '1w', $now);
is scalar @{ $week->{'points'} }, 4, 'the week window keeps every sample in the week';
is $week->{'hours'}, 48, 'over the span the samples actually cover';
cmp_ok abs($week->{'change'} - 30), '<', 0.001, 'the change is the fall over the week';
cmp_ok abs($week->{'per_day'} - 15), '<', 0.001, 'and the pace is scaled to a day';

my $last_hour = &subs::ai_balance_window(\@aligned_points, '1h', $aligned);
is $last_hour->{'window'}, '1h', 'the hour window names itself';
cmp_ok abs($last_hour->{'hours'} - 58 / 60), '<', 0.001, 'and covers the bars\' fifty-eight minutes';
is scalar @{ $last_hour->{'points'} }, 2, 'with the sample and its interpolated edge';
my $unknown_window = &subs::ai_balance_window(\@points, 'nonsense', $now);
is $unknown_window->{'window'}, '1d', 'an unknown window reads as the day';

# A rise is money put in, not a negative burn. Consumption counts only the
# falls, so the pace stays at zero and there is no runway to promise.
my $rise = [ { t => $now - 12 * $H, v => 10 }, { t => $now, v => 20 } ];
my $up = &subs::ai_balance_window($rise, '1d', $now);
is $up->{'consumption'}, 0, 'a top-up adds no consumption';
is $up->{'per_day'}, 0, 'and never reads as a negative rate';
ok !defined $up->{'runway_hours'}, 'a balance that is not falling has no runway';
is scalar @{ $up->{'topups'} }, 1, 'but the top-up is named';
cmp_ok abs($up->{'topups'}->[0]->{'amount'} - 10), '<', 0.001, 'with what was put in';
like $up->{'topups'}->[0]->{'label'}, qr/^\d\d:\d\d$/, 'and when, on the clock';

# The same burn either side of a top-up: one series jumps up 50 and settles,
# one holds level. Both spent 30 over the same 48 hours, so both must report
# 30/48 h - the top-up neither dilutes the rate nor turns it into a rise.
my $topup = [
	{ t => $now - 48 * $H, v => 100 },
	{ t => $now - 36 * $H, v => 90 },
	{ t => $now - 24 * $H, v => 140 },
	{ t => $now - 12 * $H, v => 130 },
	{ t => $now,           v => 120 },
];
my $steady = [
	{ t => $now - 48 * $H, v => 100 },
	{ t => $now - 36 * $H, v => 90 },
	{ t => $now - 24 * $H, v => 90 },
	{ t => $now - 12 * $H, v => 80 },
	{ t => $now,           v => 70 },
];
my $with_topup = &subs::ai_balance_window($topup, '1w', $now);
my $without = &subs::ai_balance_window($steady, '1w', $now);
cmp_ok abs($with_topup->{'consumption'} - 30), '<', 0.001, 'only the falls count as consumption';
cmp_ok abs($with_topup->{'per_day'} - $without->{'per_day'}), '<', 0.001,
	'a top-up does not change the drop rate the window saw';
cmp_ok abs($with_topup->{'per_day'} - 15), '<', 0.001, 'and that rate is the real burn';
is scalar @{ $with_topup->{'topups'} }, 1, 'the jump is still reported as a top-up';

# Runway is what is left over what is burning, and the expense is that burn
# carried over the usual spans.
cmp_ok abs($with_topup->{'runway_hours'} - 192), '<', 0.001,
	'runway is the balance divided by the burn (120 / 0.625 per hour)';
cmp_ok abs($with_topup->{'runway_days'} - 8), '<', 0.001, 'the same runway in days';
cmp_ok abs($with_topup->{'expense_day'} - 15), '<', 0.001, 'the daily spend is the burn';
cmp_ok abs($with_topup->{'expense_week'} - 105), '<', 0.001, 'weekly spend is seven days of it';
cmp_ok abs($with_topup->{'expense_month'} - 450), '<', 0.001, 'monthly spend is thirty days of it';

# Provider rounding is not a spend: a re-read a hair lower is not a fall.
my $rounding = &subs::ai_balance_window([
	{ t => $now - 12 * $H, v => 80 },
	{ t => $now,           v => 79.9999995 },
], '1d', $now);
is $rounding->{'consumption'}, 0, 'a sub-micro-unit wobble is not consumption';

# One point is a sample, not a pace: nothing to divide by yet.
my $one = &subs::ai_balance_window([ { t => $now - 2 * $H, v => 5 } ], '1d', $now);
is scalar @{ $one->{'points'} }, 1, 'a single sample is drawn on its own';
ok !defined $one->{'per_day'}, 'with no pace to report';
ok !defined $one->{'runway_hours'}, 'and no runway';
ok !defined $one->{'expense_day'}, 'and no expense';

# Nothing in the window is empty, not a flat line at zero.
my $old = &subs::ai_balance_window([ { t => $now - 40 * 24 * $H, v => 5 } ], '1d', $now);
is scalar @{ $old->{'points'} }, 0, 'a sample older than the window draws nothing';
ok !defined $old->{'per_day'}, 'and has no pace';

# A failed read is absent, not zero, and a future point cannot leak in.
my $noisy = [
	{ t => $now - 12 * $H, v => 80 },
	{ t => $now - 2 * $H,  v => undef },
	{ t => $now + 1 * $H,  v => 1 },
	{ t => $now,           v => 70 },
];
my $clean = &subs::ai_balance_window($noisy, '1d', $now);
is scalar @{ $clean->{'points'} }, 2, 'undef and future samples are ignored';

# The line itself: no NaN, no unescaped text, and one point still draws.
my $svg = &subs::ai_balance_sparkline($day->{'points'}, $day->{'start'}, $now, 320, 80);
like $svg, qr/^<svg class="balance_spark"/, 'the sparkline is an svg';
like $svg, qr/<polyline points="[\d., ]+"/, 'with a polyline of numbers';
unlike $svg, qr/NaN|undef/, 'and nothing unrenderable';
my $single = &subs::ai_balance_sparkline([ { t => $now, v => 3 } ], $now - $H, $now, 320, 80);
like $single, qr/<svg/, 'one point still draws';

is &subs::ai_balance_span_label(0.5), '30 min', 'a short span reads in minutes';
is &subs::ai_balance_span_label(5), '5 h', 'a day span reads in hours';
is &subs::ai_balance_span_label(24), '24 h', '24 hours keeps hours';
is &subs::ai_balance_span_label(48), '2 d', 'two days crosses to days';
is &subs::ai_balance_span_label(168), '7 d', 'a week reads in days';
is &subs::ai_balance_runway_words(240), '10 days', 'the runway reads in whole days';
is &subs::ai_balance_runway_words(24), '1 day', 'and a single day stays singular';
is &subs::ai_balance_runway_words(0.01), 'under a minute', 'a tiny runway still names a unit';
is &subs::ai_balance_runway_at_label(ts(2026, 12, 9, 21, 33)), 'Dec 9, 2026 9:33pm',
	'the zero point is named on the clock';
is &subs::ai_balance_runway_at_label(undef), '', 'no zero point has no label';

is &subs::currency_money(12.345), '12.35', 'normal money keeps two decimals';
is &subs::currency_money(0.0042), '0.0042', 'a slow spend keeps four';

# ---- the Ollama cloud balance ------------------------------------------------
# ollama.com's GET /api/balance answers with the remaining included credits for
# the plan's period, that period's allowance, and any separate purchased credits.
# The row a person sees is the two it can still spend, in USD.
my $ollama_new = &subs::ai_ollama_balance_row({
	included  => { balance_usd => 72.5, allowance_usd => 100, period => { from => '2026-11-15T00:00:00Z', until => '2026-12-15T00:00:00Z' } },
	purchased => { balance_usd => 25 },
});
is $ollama_new->{'available'}, 97.5, 'included and purchased credits are the available balance';
is $ollama_new->{'currency'}, 'USD', 'the cloud balance is in dollars';
is $ollama_new->{'note'}, undef, 'a readable balance needs no note';

my $ollama_included_only = &subs::ai_ollama_balance_row({
	included => { balance_usd => 40, allowance_usd => 100 },
});
is $ollama_included_only->{'available'}, 40, 'a plan with no purchased credits reads the included credits';

my $ollama_purchased_only = &subs::ai_ollama_balance_row({
	included => {}, purchased => { balance_usd => 5.25 },
});
is $ollama_purchased_only->{'available'}, 5.25, 'purchased credits count without an included figure';

my $ollama_legacy = &subs::ai_ollama_balance_row({
	included => { session => { remaining_percent => 75, resets_at => '2026-12-01T07:00:00Z' }, weekly => { remaining_percent => 40, resets_at => '2026-12-05T00:00:00Z' } },
	purchased => { balance_usd => 0 },
});
ok !defined $ollama_legacy->{'available'}, 'a percentage-only plan reports no money balance';
like $ollama_legacy->{'note'}, qr/percent/i, 'and says why rather than inventing a number';

my $ollama_refused = &subs::ai_ollama_balance_row(undef, 401);
ok !defined $ollama_refused->{'available'}, 'a refused key reads no balance';
like $ollama_refused->{'note'}, qr/key/i, 'and names the key';
my $ollama_unreachable = &subs::ai_ollama_balance_row(undef);
like $ollama_unreachable->{'note'}, qr/could not read/i, 'a missing answer says it could not read';

# The source is one house setting; a select stores its value JSON-quoted. When a
# machine has no row of its own, the choice it follows rides on the shared reading
# (which syncs quickly), and an explicit row always wins over it.
{
	local *subs::setting_grabber = sub { return '"cloud"' };
	local *subs::ai_balance_report = sub { return { ollama_source => 'local' } };
	is &subs::ai_ollama_balance_source(), 'cloud', 'a quoted select value reads as the cloud source';
}
{
	local *subs::setting_grabber = sub { return 'ollama.com' };
	is &subs::ai_ollama_balance_source(), 'cloud', 'the old spelling is still the cloud source';
}
{
	local *subs::setting_grabber = sub { return undef };
	local *subs::ai_balance_report = sub { return {} };
	is &subs::ai_ollama_balance_source(), 'local', 'an unset choice with nothing on the reading stays local';
}
{
	local *subs::setting_grabber = sub { return 'nonsense' };
	is &subs::ai_ollama_balance_source(), 'local', 'an unknown choice falls back to local';
}
# A machine that never touched the dropdown follows the source recorded on the
# shared reading, so the elected reader reads the source a person chose elsewhere
# even when the settings table has not caught up.
{
	local *subs::setting_grabber = sub { return undef };
	local *subs::ai_balance_report = sub { return { at => 1, rows => [], history => {}, ollama_source => 'cloud' } };
	is &subs::ai_ollama_balance_source(), 'cloud', 'no local row follows cloud from the shared reading';
	is &subs::ai_ollama_balance_source({ ollama_source => 'cloud' }), 'cloud', 'and a passed report is read without another lookup';
}
{
	local *subs::setting_grabber = sub { return 'local' };
	local *subs::ai_balance_report = sub { return { ollama_source => 'cloud' } };
	is &subs::ai_ollama_balance_source(), 'local', 'an explicit local row wins over the reading';
}

# A machine with an explicit choice writes it onto the shared reading; one with
# none writes nothing. The update names only that key and only when it differs.
{
	my (@got_sql, @got_params);
	local *subs::setting_grabber = sub { return 'cloud' };
	local *subs::rightNow = sub { return 1796000000000 };
	local *subs::db_query = sub { my $sql = shift; push @got_sql, $sql; @got_params = @_; return 1 };
	my $wrote = &subs::ai_balance_source_publish();
	ok $wrote, 'an explicit choice is published to the reading';
	like $got_sql[0], qr/json_set\(data, '\$\.ollama_source', \?\)/, 'the update sets only the ollama_source key';
	like $got_sql[0], qr/json_valid\(data\)/, 'and leaves a row whose data is not JSON alone';
	is $got_params[0], 'cloud', 'with the chosen source';
}
{
	my $called = 0;
	local *subs::setting_grabber = sub { return undef };
	local *subs::db_query = sub { $called++; return 1 };
	ok !&subs::ai_balance_source_publish(), 'a machine with no choice publishes nothing';
	is $called, 0, 'and runs no update';
}
# The report keeps the source stamped on it, so a sync carries the choice.
{
	local *subs::db_select_simple = sub { FakeSince->new([ { data => '{"at":1,"rows":[],"history":{},"ollama_source":"cloud"}' } ]) };
	local *subs::cache_get = sub { undef };
	my $r = &subs::ai_balance_report();
	is $r->{'ollama_source'}, 'cloud', 'the report keeps the source stamped on the reading';
}

# ---- the bars' clock --------------------------------------------------------
my $hour_edges = &subs::ai_balance_edges('1h', $aligned);
is scalar @{$hour_edges}, 30, 'the hour window has thirty bars';
is $hour_edges->[1]{'start'} - $hour_edges->[0]{'start'}, 2 * $M, 'each bar is two minutes';
is $hour_edges->[-1]{'end'} - $hour_edges->[0]{'start'}, $H, 'and together they span the hour';
is $hour_edges->[-1]{'start'}, $aligned, 'the last bar starts on the aligned clock';
is $hour_edges->[-1]{'end'}, $aligned + 2 * $M, 'and is the two minutes in progress';
like $hour_edges->[-1]{'key'}, qr/^\d{4}-\d\d-\d\d \d\d:[0-5]\d$/, 'with a minute key';
is substr($hour_edges->[-1]{'key'}, 14, 2) % 2, 0, 'that starts on an even minute';
like $hour_edges->[-1]{'label'}, qr/^\d\d:[0-5]\d$/, 'and a clock label';

my $day_edges = &subs::ai_balance_edges('1d', $now);
is scalar @{$day_edges}, 24, 'the day window has twenty-four bars';
is $day_edges->[1]{'start'} - $day_edges->[0]{'start'}, $H, 'each bar is an hour';
is $day_edges->[-1]{'end'}, $aligned + $H, 'the last bar is the hour in progress... and its end';
cmp_ok $day_edges->[-1]{'start'}, '<=', $now, 'started already';
cmp_ok $day_edges->[-1]{'end'}, '>', $now, 'and has not ended';
like $day_edges->[-1]{'label'}, qr/^\d\d:00$/, 'labelled on the hour';

my $week_edges = &subs::ai_balance_edges('1w', $now);
is scalar @{$week_edges}, 7, 'the week window has seven bars';
is $week_edges->[1]{'start'} - $week_edges->[0]{'start'}, 24 * $H, 'each bar is a day';
like $week_edges->[-1]{'key'}, qr/^\d{4}-\d\d-\d\d$/, 'with a date key';
is $week_edges->[-1]{'key'}, '2023-11-14', 'the last bar is today';
cmp_ok $week_edges->[-1]{'end'}, '>', $now, 'and runs to tomorrow midnight';
cmp_ok $week_edges->[0]{'start'}, '<=', $now - 6 * 24 * $H, 'the first starts six days back';

my $month_edges = &subs::ai_balance_edges('1m', $now);
is scalar @{$month_edges}, 30, 'the month window has a bar per day of November';
is $month_edges->[-1]{'key'}, '2023-11-14', 'ending today';

my $year_edges = &subs::ai_balance_edges('1y', $now);
is scalar @{$year_edges}, 12, 'the year window has twelve monthly bars';
like $year_edges->[0]{'key'}, qr/^\d{4}-12$/, 'beginning in December a year back';
is $year_edges->[-1]{'key'}, '2023-11', 'and ending this month';
is $year_edges->[-1]{'start'}, &subs::ai_local_midnight_ms(ts(2023, 11, 1, 0)),
	'on the first of the month';
is $year_edges->[0]{'label'}, 'Dec 2022', 'labelled with the month and year';
my $year_gaps = 0;
for my $i ( 1 .. $#$year_edges ) { $year_gaps++ if $year_edges->[$i]{'start'} != $year_edges->[$i - 1]{'end'}; }
is $year_gaps, 0, 'the months stay contiguous';

my $fall_back;
my $spring;

# A clock change must not skip or overlap a midnight: the bars stay contiguous
# and the day that lost or gained an hour is still one bar.
{
	local $ENV{'TZ'} = 'America/New_York';
	POSIX::tzset();
	$fall_back = &subs::ai_balance_edges('1w', ts(2026, 11, 2, 12));
	$spring = &subs::ai_balance_edges('1w', ts(2026, 3, 9, 12));
}
POSIX::tzset();
for my $case ( [ 'fall back', $fall_back, 25 ], [ 'spring forward', $spring, 23 ] ) {
	my ($name, $edges, $long) = @{$case};
	my $gaps = 0;
	for my $i ( 1 .. $#$edges ) { $gaps++ if $edges->[$i]{'start'} != $edges->[$i-1]{'end'}; }
	is $gaps, 0, "the days stay contiguous across the $name";
	ok grep({ abs((($_->{'end'} - $_->{'start'}) / $H) - $long) < 0.001 } @{$edges}),
		"and the $name day is $long hours";
	like $edges->[-1]{'key'}, qr/^2026-(?:11|03)-\d\d$/, 'with today as the last bar';
}

# The ledger's earliest minute, read back as an instant in local time.
{
	package FakeSince;
	sub new { return bless { rows => $_[1] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
}
package main;
{
	no warnings 'redefine';
	local *subs::db_query = sub { FakeSince->new([ { m => '2026-11-02 10:05' } ]) };
	is &subs::ai_spend_since(), ts(2026, 11, 2, 10, 5), 'the ledger start is read back as an instant';
	local *subs::db_query = sub { FakeSince->new([ { m => undef } ]) };
	ok !defined &subs::ai_spend_since(), 'an empty ledger has no start';
}

# ---- the inferred token price ----------------------------------------------
# The price the stats line prices a conversation with: the money a balance fell
# over a window divided by the tokens the same account's calls banked in it. A
# rise is a top-up, not a negative spend, and a reading outside the window is
# not part of its fall.
is &subs::ai_balance_fall([
	{ t => 3000, v => 10 },
	{ t => 1000, v => 20 },
	{ t => 2000, v => 15 },
	{ t => 4000, v => 18 },
], 1000, 3000), 10, 'only the drops inside the window count, in clock order';
is &subs::ai_balance_fall([ { t => 1000, v => 20 }, { t => 2000, v => 30 } ], 1000), 0,
	'a top-up is a rise, not a negative fall';
is &subs::ai_balance_fall([], 1000), 0, 'no readings is no fall';
{
	no warnings 'redefine';
	local %subs::ai_token_price_cache = ();
	local *subs::rightNow = sub { return 1_000_000_000 };
	local *subs::crypto_report_currency = sub { return 'USD' };
	local *subs::ai_spend_minute_key = sub { return '2026-01-01 00:00' };
	local *subs::ai_balance_report = sub {
		return { history => { ollama => [
			{ t => 1_000_000_000 - 7 * 86400000, v => 20, c => 'USD' },
			{ t => 1_000_000_000 - 86400000, v => 10, c => 'USD' },
		] } };
	};
	local *subs::db_query = sub {
		return FakeSince->new([
			{ provider => 'ollama_cloud', tokens => 8000 },
			{ provider => 'ollama_remote', tokens => 2000 },
			{ provider => 'cloudflare', tokens => 50000 },
		]);
	};
	is &subs::ai_token_price('1w'), 1,
		'the fall over the week prices the account\'s own and aliased tokens, not a free provider\'s';
	local %subs::ai_token_price_cache = ();
	local *subs::ai_balance_report = sub { return { history => {} } };
	ok !defined &subs::ai_token_price('1w'), 'with no balance history there is no price to show';
}

# ---- the ledger's minutes and sessions --------------------------------------
is &subs::ai_spend_minute_ms('2026-11-02 10:05'), ts(2026, 11, 2, 10, 5),
	'a minute key is read back as its instant';
ok !defined &subs::ai_spend_minute_ms('not a minute'), 'and anything else has no instant';
ok !defined &subs::ai_spend_minute_ms(undef), 'including nothing at all';
{
	no warnings 'redefine';
	# One provider, two roles: a burst from 10:00 to 10:06, then a lone call at
	# 10:30. The gap over the threshold starts a second session.
	local *subs::db_query = sub {
		FakeSince->new([
			{ provider => 'deepseek', role => 'help_assistant', minute => '2026-11-02 10:00', tokens => 100, calls => 1 },
			{ provider => 'deepseek', role => 'help_assistant', minute => '2026-11-02 10:05', tokens => 200, calls => 1 },
			{ provider => 'deepseek', role => 'eval_assistant', minute => '2026-11-02 10:06', tokens => 50,  calls => 2 },
			{ provider => 'deepseek', role => 'help_assistant', minute => '2026-11-02 10:30', tokens => 300, calls => 1 },
		]);
	};
	my $sessions = &subs::ai_spend_sessions();
	my $deepseek = $sessions->{'providers'}->{'deepseek'};
	is $deepseek->{'sessions'}, 2, 'a gap over fifteen minutes starts a second session';
	is $deepseek->{'active_ms'}, 8 * 60_000,
		'and the span counts each session from its first call to its last minute';
	is $deepseek->{'calls'}, 5, 'the calls are summed';
	is $deepseek->{'tokens'}, 650, 'and the tokens with them';
	is $deepseek->{'roles'}->{'help_assistant'}->{'sessions'}, 2,
		'a role keeps its own sessions';
	is $deepseek->{'roles'}->{'help_assistant'}->{'active_ms'}, 7 * 60_000,
		'with its own time in use';
	is $deepseek->{'roles'}->{'help_assistant'}->{'tokens'}, 600, 'and its tokens';
	is $deepseek->{'roles'}->{'eval_assistant'}->{'sessions'}, 1, 'a short role has one session';
	is $deepseek->{'roles'}->{'eval_assistant'}->{'active_ms'}, 60_000, 'of one minute';
	is $sessions->{'all'}->{'sessions'}, 2, 'all providers together are two sessions';
	is $sessions->{'all'}->{'active_ms'}, 8 * 60_000, 'and the same time in use';
	my $joined = &subs::ai_spend_sessions('', 60 * 60 * 1000);
	is $joined->{'providers'}->{'deepseek'}->{'sessions'}, 1,
		'a wider gap threshold joins the burst and the later call';
	is $joined->{'providers'}->{'deepseek'}->{'active_ms'}, 31 * 60_000,
		'and counts the whole span';
	local *subs::db_query = sub { FakeSince->new([]) };
	my $empty = &subs::ai_spend_sessions();
	is_deeply $empty->{'providers'}, {}, 'an empty ledger has no provider';
	is $empty->{'all'}->{'active_ms'}, 0, 'and no time in use';
}

# ---- a fall spread across the bars it covers --------------------------------
my $spread_points = [
	{ t => $aligned - 5 * $H, v => 100 },
	{ t => $aligned - 4 * $H, v => 90 },   # 10 over that hour
	{ t => $aligned - 3 * $H, v => 90 },
	{ t => $aligned - 2 * $H, v => 95 },   # a top-up
	{ t => $aligned - 1 * $H, v => 90 },   # 5 over that hour
	{ t => $aligned,          v => 90 },
];
my $spread = &subs::ai_balance_buckets($spread_points, '1d', $aligned, {});
is $spread->{'count'}, 24, 'twenty-four hourly bars';
is $spread->{'samples'}, 6, 'six readings inside the day';
cmp_ok abs($spread->{'total'} - 15), '<', 0.001, 'the day spent the two falls';
cmp_ok abs($spread->{'buckets'}->[18]->{'spend'} - 10), '<', 0.001,
	'a fall wholly inside an hour lands in that hour';
cmp_ok abs($spread->{'buckets'}->[20]->{'spend'}), '<', 0.001,
	'the hour before the top-up holds no spend of its own';
cmp_ok abs($spread->{'buckets'}->[21]->{'spend'} - 5), '<', 0.001,
	'the later fall lands in the hour it covers';
cmp_ok abs($spread->{'buckets'}->[22]->{'spend'}), '<', 0.001,
	'and not in the one after it';
my $spend_sum = 0;
$spend_sum += $_->{'spend'} for @{ $spread->{'buckets'} };
cmp_ok abs($spend_sum - $spread->{'total'}), '<', 0.001, 'the bars add up to the day';
my $share_sum = 0;
$share_sum += $_->{'share'} for @{ $spread->{'buckets'} };
cmp_ok abs($share_sum - 100), '<', 0.001, 'and the shares add up to the whole';
cmp_ok abs($spread->{'max'} - 10), '<', 0.001, 'the busiest hour sets the scale';
is $spread->{'peak'}->{'key'}, $spread->{'buckets'}->[18]->{'key'}, 'and is named as the peak';

# A fall between two readings inside the reader's own cadence is split by time
# across the bars it covers, so a short ten-minute fall is not dumped whole into
# one two-minute slice.
my $fine = &subs::ai_balance_buckets([
	{ t => $aligned - 10 * $M, v => 90 },
	{ t => $aligned,           v => 80 },
], '1h', $aligned, {});
cmp_ok abs($fine->{'total'} - 10), '<', 0.001,
	'the ten-minute fall is counted in full';
cmp_ok abs($fine->{'buckets'}->[24]->{'spend'} - 2), '<', 0.001,
	'spread over the five two-minute bars it covers';
cmp_ok abs($fine->{'buckets'}->[28]->{'spend'} - 2), '<', 0.001,
	'with none of it lost in the middle';
cmp_ok abs($fine->{'buckets'}->[0]->{'spend'}), '<', 0.001,
	'and the earlier bars hold none of it';
cmp_ok abs($fine->{'buckets'}->[-1]->{'spend'}), '<', 0.001,
	'and the bar in progress has not spent yet';

# A fall across a longer gap has no readings to place it in the bars between.
# Spreading it evenly would print the same invented cost on every hour of an
# overnight sleep, so it is booked where it was read - the bar holding the
# later reading - and the unread bars stay empty.
my $gap = &subs::ai_balance_buckets([
	{ t => $aligned - $H, v => 90 },
	{ t => $aligned,      v => 80 },
], '1h', $aligned, {});
cmp_ok abs($gap->{'buckets'}->[28]->{'spend'} - $gap->{'total'}), '<', 0.001,
	'a fall across a long gap lands in the bar that closes it';
cmp_ok abs($gap->{'buckets'}->[0]->{'spend'}), '<', 0.001,
	'and is not spread across the unread bars';
cmp_ok abs($gap->{'total'} - (10 * 58 / 60)), '<', 0.001, 'while the money is still counted';

# The history is thinned to one point an hour once it is a day old, so a past
# day's readings sit a little over an hour apart. That is the normal spacing,
# not an unobserved gap: a sixty-five minute fall must still spread across the
# two hourly bars it touches rather than collapse into one and blank the other.
my $thinned = &subs::ai_balance_buckets([
	{ t => $aligned - 65 * $M, v => 100 },
	{ t => $aligned,            v => 90 },
], '1d', $aligned, {});
cmp_ok abs($thinned->{'buckets'}->[21]->{'spend'} - (10 * 5 / 65)), '<', 0.001,
	'a thinned hourly gap spreads to the bar it opens in';
cmp_ok abs($thinned->{'buckets'}->[22]->{'spend'} - (10 * 60 / 65)), '<', 0.001,
	'and to the bar it closes in, not lumped into one';
cmp_ok abs($thinned->{'total'} - 10), '<', 0.001, 'with the fall counted once';

# A fall that began before the window is carried in at the left edge.
my $edge = &subs::ai_balance_buckets([
	{ t => $aligned - 30 * $H, v => 200 },
	{ t => $aligned - 12 * $H, v => 100 },
], '1d', $aligned, {});
cmp_ok $edge->{'total'}, '>', 0, 'the drop across the window edge is counted';
cmp_ok abs($edge->{'buckets'}->[10]->{'spend'} - $edge->{'total'}), '<', 0.001,
	'and the eighteen-hour gap books in the hour it was read, not eleven even shares';
cmp_ok abs($edge->{'buckets'}->[0]->{'spend'}), '<', 0.001,
	'leaving the hours in between empty';
my $edge_sum = 0;
$edge_sum += $_->{'spend'} for @{ $edge->{'buckets'} };
cmp_ok abs($edge_sum - $edge->{'total'}), '<', 0.001, 'and the bars still add up';

# The year draws calendar months, and a fall inside one lands in that month.
my $year_bars = &subs::ai_balance_buckets([
	{ t => ts(2023, 10, 1, 0), v => 100 },
	{ t => ts(2023, 11, 1, 0), v => 90 },
], '1y', ts(2023, 11, 14, 12), {});
is $year_bars->{'granularity'}, 'month', 'the year bars are calendar months';
is scalar @{ $year_bars->{'buckets'} }, 12, 'twelve of them';
is $year_bars->{'buckets'}->[-2]->{'key'}, '2023-10', 'October is the bar before this one';
cmp_ok abs($year_bars->{'buckets'}->[-2]->{'spend'} - 10), '<', 0.001,
	'a fall inside October lands in it';

# A flat balance is empty, not a busy bar.
my $flat = &subs::ai_balance_buckets([
	{ t => $aligned - 2 * $H, v => 5 },
	{ t => $aligned,          v => 5 },
], '1d', $aligned, {});
is $flat->{'total'}, 0, 'a balance that held steady spent nothing';
ok !$flat->{'peak'}, 'and has no busiest bar';

# ---- tokens beside the bars -------------------------------------------------
{
	my $key = $spread->{'buckets'}->[18]->{'key'};
	my $ledger_since = $aligned - 12 * $H;
	my $with_tokens = &subs::ai_balance_buckets($spread_points, '1d', $aligned, {
		$key => { tokens => 1200, calls => 4, models => { 'gpt-4o' => 800, 'deepseek-chat' => 400 } },
	}, $ledger_since);
	is $with_tokens->{'buckets'}->[18]->{'tokens'}, 1200, 'a bar carries its token count';
	is $with_tokens->{'buckets'}->[18]->{'calls'}, 4, 'and its calls';
	is $with_tokens->{'buckets'}->[18]->{'top_model'}, 'gpt-4o', 'and names the busiest model';
	like $with_tokens->{'buckets'}->[18]->{'models_text'}, qr/gpt-4o 800/,
		'with the split across models';
	is $with_tokens->{'buckets'}->[17]->{'tokens'}, 0, 'a bar with no ledger row is zero';
	is $with_tokens->{'tokens'}, 1200, 'the window totals its tokens';
	is $with_tokens->{'buckets'}->[0]->{'tracked'}, 0, 'a bar before the ledger is untracked';
	is $with_tokens->{'buckets'}->[18]->{'tracked'}, 1, 'a bar inside it is tracked';
	is $with_tokens->{'buckets'}->[17]->{'models_text'}, '', 'one model is not a split';
}

# ---- the drawing ------------------------------------------------------------
my $bar_svg = &subs::ai_balance_bars($spread, 320, 48, {
	detail => 'D {0} {1} {2} {3} {4}', untracked => 'U {0} {1} {2}',
	model => 'M {0}', models => 'S {0}',
});
like $bar_svg, qr/^<svg class="balance_bars"/, 'the bars are an svg';
is scalar(() = $bar_svg =~ /<rect class="peak"/g), 1, 'the busiest bar is marked';
is scalar(() = $bar_svg =~ /<rect class="hit"/g), 24, 'and every bar has a hit column';
is scalar(() = $bar_svg =~ /<rect(?![^>]*class="hit")/g), 24, 'with one visible bar each';
like $bar_svg, qr/data-bk="2023-11-1\d \d\d"/, 'each bar carries its key';
like $bar_svg, qr/data-amt="\d+\.\d{6}"/, 'and its amount for the line';
like $bar_svg, qr/data-detail-template="D \{0\} \{1\} \{2\} \{3\} \{4\}"/, 'with the translated line templates';
like $bar_svg, qr/data-untracked-template="U \{0\} \{1\} \{2\}"/, 'both the tracked and untracked lines';
unlike $bar_svg, qr/NaN|undef/, 'and nothing unrenderable';
is &subs::ai_balance_bars({ buckets => [] }, 320, 48), '', 'no bars draws nothing';

# ---- the currency picker ----------------------------------------------------
{
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::crypto_rates_read = sub {
		return { base => 'CAD', at => 1, rates => { CAD => 1, USD => 1.40, EUR => 1.55, JPY => 200 } };
	};
	my ($base, $codes) = &subs::currency_options('USD');
	is $base, 'CAD', 'the picker names the house currency';
	is $codes->[0]->{'code'}, 'CAD', 'which is the first option';
	is $codes->[1]->{'code'}, 'USD', "and the amount's own currency is second";
	cmp_ok abs($codes->[0]->{'rate'} - 1), '<', 0.000001, 'the house currency is one to one';
	cmp_ok abs($codes->[1]->{'rate'} - (1 / 1.40)), '<', 0.000001, 'USD is one over the CAD-per-USD rate';
	my ($eur) = grep { $_->{'code'} eq 'EUR' } @{$codes};
	ok $eur, 'a currency with a rate is offered';
	cmp_ok abs($eur->{'rate'} - (1 / 1.55)), '<', 0.000001, 'with its own converted rate';
	my %seen;
	is scalar(grep { $seen{$_->{'code'}}++ } @{$codes}), 0, 'no currency is listed twice';
	ok !grep({ $_->{'code'} eq 'BTC' } @{$codes}), 'coins are not offered as currencies';
}
{
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::exchange_rate = sub { return ($_[0] eq 'USD' && $_[1] eq 'CAD') ? 1.4 : undef };
	is &subs::currency_amount_base(70, 'USD', 'CAD'), 98, '70 USD becomes 98 CAD';
	is &subs::currency_amount_base(70, 'CAD', 'CAD'), 70, 'the house currency is already itself';
	ok !defined &subs::currency_amount_base(70, 'XYZ', 'CAD'), 'an unknown currency has no base value';
	is &subs::currency_amount_base(70, 'USD'), 98, 'the house currency is the default target';
}

# ---- the token counts a reply reports ---------------------------------------
is_deeply [ &subs::ai_usage_tokens({ usage => { prompt_tokens => 12, completion_tokens => 5 } }) ],
	[ 12, 5, 0, 0 ], 'an OpenAI-style usage is read';
is_deeply [ &subs::ai_usage_tokens({ result => { usage => { input_tokens => 7, output_tokens => 3 } } }) ],
	[ 7, 3, 0, 0 ], "and Cloudflare's nested one";
is_deeply [ &subs::ai_usage_tokens({ prompt_eval_count => 40, eval_count => 9 }) ],
	[ 40, 9, 0, 0 ], "and an Ollama's own counters, local or a peer's";
is_deeply [ &subs::ai_usage_tokens({ message => { content => 'x' } }) ],
	[ undef, undef, 0, 0 ], 'a reply with no counts is unmetered, not free';

my $report = {
	at => $now,
	rows => [ { provider => 'deepseek', label => 'DeepSeek', available => 70, currency => 'USD' } ],
	history => { deepseek => \@points, openrouter => \@points },
};

# ---- stepping away from now -------------------------------------------------
# A future period cannot be read, so it is projected from the last real balance
# and the recent burn. The line starts where the balance would be at the
# period's edge and stops at zero.
my $future = &subs::ai_balance_projection(\@points, '1d', $now, $now + 24 * $H, 1, $now);
is scalar @{ $future->{'points'} }, 61, 'a projected day is drawn from sixty-one samples';
is $future->{'points'}->[0]{'t'}, $now, 'starting where the future period starts';
is $future->{'points'}->[-1]{'t'}, $now + 24 * $H, 'and ending where it ends';
cmp_ok abs($future->{'points'}->[0]{'v'} - 70), '<', 0.001, 'at the balance left now';
cmp_ok abs($future->{'points'}->[-1]{'v'} - 46), '<', 0.001, 'falling at the rate for the span';
ok $future->{'projected'}, 'and marked as a projection';
cmp_ok abs($future->{'runway_hours'} - 70), '<', 0.001, 'its runway is what is left over the rate';
cmp_ok abs($future->{'per_day'} - 24), '<', 0.001, 'with the pace carried to the day';

my $late = &subs::ai_balance_projection(\@points, '1h', $now + 12 * $H, $now + 13 * $H, 20, $now);
is $late->{'points'}->[0]{'v'}, 0, 'a period after the balance ran out starts at zero';
is $late->{'points'}->[-1]{'v'}, 0, 'and stays there';

is &subs::ai_balance_projection_rate({ '1h' => { per_hour => undef }, '1d' => { per_hour => 2 } }, '1h'), 2,
	'a quiet hour borrows the day\'s rate for a projection';
is &subs::ai_balance_projection_rate({ '1h' => { per_hour => 3 }, '1d' => { per_hour => 2 } }, '1h'), 3,
	'and a busy hour keeps its own';
ok !defined &subs::ai_balance_projection_rate({ '1h' => { per_hour => 0 } }, '1h'),
	'a balance that is not falling has no rate to project';

is &subs::ai_balance_period_label('1d', 0, $now, $now), 'Now', 'the current period reads as now';
like &subs::ai_balance_period_label('1d', -1, $now - 2 * 24 * $H, $now - 24 * $H), qr/\d\d:\d\d/,
	'a past period names the span it drew';
like &subs::ai_balance_period_label('1d', 1, $now, $now + 24 * $H), qr/^Projected/,
	'a future period says it is projected';
my $year_label = &subs::ai_balance_period_label('1y', -1, ts(2022, 11, 1, 0), ts(2023, 11, 1, 0));
like $year_label, qr/Nov 2022/, 'a past year names its first year';
like $year_label, qr/Nov 2023/, 'and the year it ends in';
is &subs::ai_minute_key($aligned), localtime(int($aligned / 1000))->strftime('%Y-%m-%d %H:%M'),
	'a minute key is the local clock reading';

# The chart's arrows: a past offset draws that period's samples and bounds the
# ledger to it; a future offset projects and has no bars to press.
{
	local *subs::crypto_report_currency = sub { 'USD' };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_daily_since = sub { undef };
	my (@ledger, @daily);
	local *subs::ai_spend_buckets = sub { push @ledger, [@_]; {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };
	local *subs::ai_spend_daily_buckets = sub { push @daily, [@_]; {} };
	local *subs::ai_spend_daily_roles = sub { {} };
	my $past = &subs::ai_balance_chart($report, $now, -1);
	my $past_day = $past->{'series'}->[0]->{'windows'}->{'1d'};
	is $past->{'offset'}, -1, 'the chart records the period it drew';
	is $past_day->{'offset'}, -1, 'and so does its window';
	is $past_day->{'line'}->{'now'}, $now - 24 * $H, 'the past day ends a day ago';
	ok $past_day->{'can_next'}, 'it can step forward toward now';
	ok !$past_day->{'can_prev'}, 'but not further back than the oldest sample';
	is scalar @ledger, 4, 'the per-call ledger is read once for each fine window';
	is scalar @daily, 2, 'and the year reads the day rollup for its months and days';
	ok defined $ledger[0]->[2], 'bounded at the period\'s own end';
	like $ledger[0]->[2], qr/^\d{4}-\d\d-\d\d \d\d:\d\d$/, 'with a minute key';

	my $older = &subs::ai_balance_chart($report, $now, -3);
	my $older_day = $older->{'series'}->[0]->{'windows'}->{'1d'};
	is scalar @{ $older_day->{'line'}->{'points'} }, 0, 'a period older than the samples draws nothing';
	ok !$older_day->{'can_prev'}, 'and has nothing further back to show';

	my $forward = &subs::ai_balance_chart($report, $now, 1);
	my $forward_day = $forward->{'series'}->[0]->{'windows'}->{'1d'};
	ok $forward_day->{'projected'}, 'a future day is marked projected';
	ok $forward_day->{'line'}->{'projected'}, 'and so is its line';
	cmp_ok abs($forward_day->{'line'}->{'points'}->[0]{'v'} - 70), '<', 0.001,
		'it starts at the balance left now';
	cmp_ok abs($forward_day->{'line'}->{'points'}->[-1]{'v'} - (70 - $forward_day->{'line'}->{'per_hour'} * 24)), '<', 0.001,
		'and falls at the recent rate';
	is $forward_day->{'bars'}->{'count'}, 0, 'a projection has no bars to press';
	is scalar @{ $forward_day->{'roles'} }, 0, 'and no roles to attribute';
	ok $forward_day->{'can_next'}, 'the arrows may step further into the runway';
	ok $forward_day->{'can_prev'}, 'and back toward now';
}

# ---- the period markup ------------------------------------------------------
# The arrows replace the whole plot with one the route rendered, so the period's
# label and what the arrows may do travel on the element. A projected period
# draws its runway and no bars, because there is nothing to press.
{
	my $mt = Mojo::Template->new(vars => 1, auto_escape => 1, namespace => 'BalanceRenderTest');
	my $src = read_file("$FindBin::Bin/../templates/apps/intelligence/cost_plot.html.ep");
	my $render = sub {
		my ($wd) = @_;
		return $mt->render($src, {
			series => { provider => 'deepseek', currency => 'USD' },
			window => '1d',
			wd => $wd,
			series_currency => 'USD',
			window_label => { '1d' => 'configure.last_day' },
			hidden => 0,
		});
	};
	my $line = &subs::ai_balance_window(\@points, '1d', $now);
	my $bars = &subs::ai_balance_buckets(\@points, '1d', $now, {});
	my $now_html = $render->({
		line => $line, bars => $bars, roles => [], per_k => undef, house_tokens => 0,
		offset => 0, period_label => 'Now', can_prev => 1, can_next => 1, projected => 0,
	});
	is $@, '', 'the current period renders';
	like $now_html, qr/class="balance_plot" window="1d"/, 'the plot names its window';
	like $now_html, qr/data-offset="0"/, 'and its period offset';
	like $now_html, qr/data-label="Now"/, 'with the label the arrows show';
	like $now_html, qr/data-can-prev="1"/, 'and both steps enabled';
	like $now_html, qr/data-can-next="1"/, 'as the chart reported';
	like $now_html, qr/class="balance_spark"/, 'the line is drawn';
	like $now_html, qr/class="balance_hours"/, 'with the bars beneath it';
	like $now_html, qr/left at this rate \(/, 'the runway names the date it would run out';

	my $year_html = $mt->render($src, {
		series => { provider => 'deepseek', currency => 'USD' },
		window => '1y',
		wd => {
			line => &subs::ai_balance_window(\@points, '1y', $now),
			bars => &subs::ai_balance_buckets(\@points, '1y', $now, {}),
			roles => [], per_k => undef, house_tokens => 0,
			offset => 0, period_label => 'Now', can_prev => 0, can_next => 0, projected => 0,
		},
		series_currency => 'USD',
		window_label => { '1y' => 'configure.last_year' },
		hidden => 0,
	});
	is $@, '', 'the year period renders';
	like $year_html, qr/window="1y"/, 'the year plot names its window';
	like $year_html, qr/Last Year/, 'and its bars heading reads Last Year';

	my $fwd_html = $render->({
		line => &subs::ai_balance_projection(\@points, '1d', $now, $now + 24 * $H, 1, $now),
		bars => { buckets => [], count => 0, samples => 0, total => 0 },
		roles => [], per_k => undef, house_tokens => 0,
		offset => 1, period_label => 'Projected \x{b7} Nov 15', can_prev => 1, can_next => 1, projected => 1,
	});
	like $fwd_html, qr/data-projected="1"/, 'a future period says it is projected';
	like $fwd_html, qr/Projected forward/, 'with the words to match';
	like $fwd_html, qr/class="balance_spark"/, 'it still draws its runway';
	unlike $fwd_html, qr/class="balance_hours"/, 'and has no bars to press';

	my $past_html = $render->({
		line => { points => [], start => $now - 48 * $H, now => $now - 24 * $H, hours => 24 },
		bars => { buckets => [], count => 0, samples => 0, total => 0 },
		roles => [], per_k => undef, house_tokens => 0,
		offset => -2, period_label => 'Nov 12 \x{b7} Nov 13', can_prev => 0, can_next => 1, projected => 0,
	});
	like $past_html, qr/No readings in this period/, 'an empty past period says so';
	unlike $past_html, qr/Collecting samples/, 'rather than reading as a live window';
	like $past_html, qr/data-can-prev="0"/, 'and its back arrow is off';
}

{
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::exchange_rate = sub { return ($_[0] eq 'USD' && $_[1] eq 'CAD') ? 1.5 : undef };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_buckets = sub {
		my ($granularity, $since) = @_;
		return $granularity eq 'day'
			? { deepseek => { '2023-11-14' => { tokens => 900, calls => 3, models => { 'gpt-4o' => 900 } } } }
			: {};
	};
	local *subs::ai_spend_roles = sub {
		return { deepseek => { help_assistant => 700, eval_assistant => 200 } };
	};
	local *subs::ai_spend_sessions = sub {
		return {
			providers => { deepseek => { active_ms => 3600000, sessions => 2, roles => { help_assistant => { active_ms => 3600000, sessions => 2 } } } },
			all => { active_ms => 3600000, sessions => 2 },
		};
	};
	my $chart = &subs::ai_balance_chart($report, $now);
	is scalar @{ $chart->{'series'} }, 2, 'the registered provider and the house total are charted';
	is $chart->{'series'}->[0]->{'provider'}, 'deepseek', 'with its own name';
	is $chart->{'base'}, 'CAD', 'the chart names the house currency';
	is $chart->{'series'}->[0]->{'currency'}, 'CAD', 'and the balance is shown in it';
	is $chart->{'series'}->[0]->{'source_currency'}, 'USD', 'the provider currency is kept';
	is $chart->{'series'}->[0]->{'source_available'}, 70, 'and the provider figure is kept for the picker';
	ok $chart->{'converted'}, 'the chart records that it converted';
	is_deeply $chart->{'unconverted'}, [], 'and nothing was left behind';
	cmp_ok abs($chart->{'series'}->[0]->{'available'} - 105), '<', 0.001,
		'70 USD at 1.5 is 105 CAD';
	is_deeply $chart->{'windows'}, [ '1h', '1d', '1w', '1m', '1y' ], 'the chart offers the five windows';
	my $one_day = $chart->{'series'}->[0]->{'windows'}->{'1d'};
	ok $one_day->{'line'}, 'each window carries its line';
	ok $one_day->{'bars'}, 'and its bars';
	is $one_day->{'bars'}->{'count'}, 24, 'with twenty-four of them';
	my $raw_bars = &subs::ai_balance_buckets(\@points, '1d', $now, {});
	my $raw_line = &subs::ai_balance_window(\@points, '1d', $now);
	cmp_ok abs($one_day->{'line'}->{'change'} - $raw_line->{'change'} * 1.5), '<', 0.001,
		'and the fall is converted by the same rate';
	cmp_ok abs($one_day->{'line'}->{'per_day'} - $one_day->{'line'}->{'change'} / $one_day->{'line'}->{'hours'} * 24), '<', 0.001,
		'with the pace spread over the hours the window covers';
	cmp_ok abs($one_day->{'bars'}->{'total'} - $raw_bars->{'total'} * 1.5), '<', 0.001,
		'the bars are the same day converted by the same rate';
	is scalar @{ $one_day->{'roles'} }, 2, 'and the roles the ledger recorded are listed';
	is $one_day->{'roles'}->[0]->{'label'}, 'Guide', 'largest first, by its app name';
	is $one_day->{'roles'}->[0]->{'role'}, 'help_assistant', 'with the role kept';
	cmp_ok abs($one_day->{'roles'}->[0]->{'share'} - (700 / 900 * 100)), '<', 0.001,
		'and its share of the window';
	is $one_day->{'roles'}->[0]->{'active_ms'}, 3600000, 'and the time that role was in use';
	is $one_day->{'active_ms'}, 3600000, 'the window carries the account\'s time in use';
	is $one_day->{'sessions'}, 2, 'and how many sessions made it';
	ok !defined $one_day->{'per_active_hour'}, 'the per-hour rate needs a ledger that covers the window';
	ok !defined $one_day->{'tokens_per_hour'}, 'and so does the tokens-per-hour rate';
	ok !defined $one_day->{'roles'}->[0]->{'cost'}, 'a role has no money split without a price per token';
	ok !defined $one_day->{'per_k'}, 'the cost per thousand tokens needs both sides measured';
	my $week_window = $chart->{'series'}->[0]->{'windows'}->{'1w'};
	is scalar @{ $week_window->{'compare'} || [] }, 1, 'a single account has nothing to compare';
	my $year_window = $chart->{'series'}->[0]->{'windows'}->{'1y'};
	is $year_window->{'line'}->{'window'}, '1y', 'the year window names itself';
	is $year_window->{'bars'}->{'count'}, 12, 'and draws twelve monthly bars';
	is $year_window->{'bars'}->{'granularity'}, 'month', 'grouped by the calendar month';
	my $all_series = $chart->{'series'}->[1];
	is $all_series->{'provider'}, '__all', 'the total is charted after the accounts';
	is $all_series->{'label'}, 'All providers', 'under its own name';
	cmp_ok abs($all_series->{'available'} - 105), '<', 0.001, 'the total is the converted balance';
	cmp_ok abs($all_series->{'windows'}->{'1d'}->{'bars'}->{'total'} - $one_day->{'bars'}->{'total'}), '<', 0.001,
		'a single account makes the total its own spend';
}
{
	local *subs::crypto_report_currency = sub { 'CAD' };
	local *subs::exchange_rate = sub { undef };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_buckets = sub { {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };
	my $chart = &subs::ai_balance_chart($report, $now);
	is scalar @{ $chart->{'series'} }, 1, 'an account with no exchange rate keeps the total away';
	is $chart->{'series'}->[0]->{'currency'}, 'USD', 'no rate keeps the provider currency';
	ok !$chart->{'converted'}, 'and does not claim a conversion';
	is_deeply $chart->{'unconverted'}, ['USD'], 'the missing rate is named';
}
{
	local *subs::crypto_report_currency = sub { 'USD' };
	local *subs::exchange_rate = sub { die 'no rate is needed when both are USD' };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_buckets = sub { {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };
	my $chart = &subs::ai_balance_chart($report, $now);
	is $chart->{'series'}->[0]->{'currency'}, 'USD', 'a provider already in house currency stays as it is';
	ok !$chart->{'converted'}, 'with no conversion claimed';
	is_deeply $chart->{'unconverted'}, [], 'and no missing rate';
}
{
	# The cost per thousand tokens and the provider comparison show up when the
	# ledger has counted any traffic and there is a second account to compare.
	local *subs::crypto_report_currency = sub { 'USD' };
	local *subs::ai_spend_since = sub { $aligned - 60 * 24 * $H };
	local *subs::ai_spend_buckets = sub {
		my ($granularity, $since) = @_;
		return $granularity eq 'day'
			? {
				deepseek   => { '2023-11-14' => { tokens => 1000, calls => 5, models => { 'gpt-4o' => 1000 } } },
				openrouter => { '2023-11-14' => { tokens => 500,  calls => 2, models => { 'openrouter/auto' => 500 } } },
			}
			: {};
	};
	local *subs::ai_spend_roles = sub { return { deepseek => { help_assistant => 700, eval_assistant => 300 } }; };
	local *subs::ai_spend_sessions = sub {
		return {
			providers => {
				deepseek => { active_ms => 2 * $H, sessions => 3, roles => { help_assistant => { active_ms => $H, sessions => 2 } } },
			},
			all => { active_ms => 2 * $H, sessions => 3 },
		};
	};
	local *subs::exchange_rate = sub { 1 };
	my $two = {
		at => $now,
		rows => [
			{ provider => 'deepseek',   label => 'DeepSeek',   available => 70, currency => 'USD' },
			{ provider => 'openrouter', label => 'OpenRouter', available => 90, currency => 'USD' },
		],
		history => { deepseek => \@points, openrouter => \@points },
	};
	my $chart = &subs::ai_balance_chart($two, $now);
	is scalar @{ $chart->{'series'} }, 3, 'both accounts and the house total are charted';
	my $wd = $chart->{'series'}->[0]->{'windows'}->{'1w'};
	ok defined $wd->{'per_k'}, 'the week has a price per thousand tokens';
	cmp_ok abs($wd->{'per_k'} - (30 / 1000 * 1000)), '<', 0.001,
		'which is the spend over the tokens';
	is $wd->{'house_tokens'}, 1500, 'and the house total adds every account';
	is $wd->{'active_ms'}, 2 * $H, 'the window carries the account\'s time in use';
	is $wd->{'sessions'}, 3, 'over three sessions';
	cmp_ok abs($wd->{'per_active_hour'} - (30 / 2)), '<', 0.001,
		'and the rate is the money over the hours actually in use';
	cmp_ok abs($wd->{'tokens_per_hour'} - 500), '<', 0.001,
		'with the tokens per hour beside it';
	my $guide = $chart->{'series'}->[0]->{'windows'}->{'1w'}->{'roles'}->[0];
	cmp_ok abs($guide->{'cost'} - (30 * 700 / 1000)), '<', 0.001,
		'a role carries its share of the money';
	cmp_ok abs($guide->{'per_active_hour'} - (30 * 700 / 1000)), '<', 0.001,
		'and its own cost per hour in use';
	is scalar @{ $wd->{'compare'} }, 2, 'and both accounts are compared';
	is $wd->{'compare'}->[0]->{'label'}, 'DeepSeek', 'by name';
	ok length $chart->{'tz'}, 'and the chart names the clock it times its bars by';
	my $all_series = $chart->{'series'}->[2];
	is $all_series->{'provider'}, '__all', 'the house total is charted after the accounts';
	cmp_ok abs($all_series->{'available'} - 160), '<', 0.001, 'its balance adds both accounts';
	my $all_wd = $all_series->{'windows'}->{'1w'};
	cmp_ok abs($all_wd->{'bars'}->{'total'} - 2 * $wd->{'bars'}->{'total'}), '<', 0.001,
		'its bars spend what both accounts spent';
	is $all_wd->{'bars'}->{'tokens'}, 1500, 'and count both ledgers';
	cmp_ok abs($all_wd->{'per_k'} - 40), '<', 0.001,
		'the total price per thousand is total money over total tokens';
	is scalar @{ $all_wd->{'compare'} }, 2, 'the total still compares both accounts';
}

# ---- the year reads the day rollup ------------------------------------------
# A year of per-call rows is too many to group for a chart, so the year window
# reads the long-lived day rollup: the same tokens and calls, no time in use.
{
	no warnings 'redefine';
	local *subs::crypto_report_currency = sub { 'USD' };
	local *subs::exchange_rate = sub { 1 };
	local *subs::ai_spend_since = sub { $now - 60 * 24 * $H };
	local *subs::ai_spend_buckets = sub { {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };
	local *subs::ai_spend_daily_since = sub { $now - 400 * 24 * $H };
	local *subs::ai_spend_daily_buckets = sub {
		my ($granularity) = @_;
		return $granularity eq 'month'
			? { deepseek => { '2023-11' => { tokens => 900, calls => 3, models => { 'gpt-4o' => 900 } } } }
			: { deepseek => { '2023-11-14' => { tokens => 900 } } };
	};
	local *subs::ai_spend_daily_roles = sub { return { deepseek => { help_assistant => 700, eval_assistant => 200 } } };
	my $chart = &subs::ai_balance_chart($report, $now);
	my $year = $chart->{'series'}->[0]->{'windows'}->{'1y'};
	is $year->{'bars'}->{'tokens'}, 900, 'the year bars take their tokens from the day rollup';
	is $year->{'bars'}->{'granularity'}, 'month', 'still drawn as calendar months';
	my @named = grep { ($_->{'role'} || '') ne '__external' } @{ $year->{'roles'} };
	is scalar @named, 2, 'and the rollup names the roles';
	is $year->{'active_ms'}, 0, 'the rollup has no minute, so no time in use is claimed';
	ok !defined $year->{'tokens_per_hour'}, 'and no tokens-per-hour rate is invented';
	is $year->{'house_tokens'}, 900, 'the house total is the rollup total';
}

# The day-resolution inference: any token beside a fall credits the whole
# interval, and an interval with none is external.
{
	my $ext_points = [
		{ t => ts(2026, 3, 1, 0), v => 100 },
		{ t => ts(2026, 3, 3, 0), v => 90 },
		{ t => ts(2026, 3, 5, 0), v => 80 },
	];
	my $with = &subs::ai_balance_external_daily($ext_points, { '2026-03-02' => 50 });
	cmp_ok abs($with->{'external'} - 10), '<', 0.001, 'a fall with tokens on a touched day is not external';
	cmp_ok abs($with->{'tokens'} - 50), '<', 0.001, 'and the day tokens are counted once';
	my $without = &subs::ai_balance_external_daily($ext_points, {});
	cmp_ok abs($without->{'external'} - 20), '<', 0.001, 'with no tokens every fall is external';
}

my $no_rows = &subs::ai_balance_chart({ at => $now, rows => [], history => { deepseek => \@points } }, $now);
is scalar @{ $no_rows->{'series'} }, 0, 'history without a registered row draws nothing';

# ---- the time-in-use and role lines ------------------------------------------
{
	no warnings 'redefine';
	local *subs::ui = sub { return $_[0] };
	local *subs::lang = sub { my ($key, $value) = @_; return defined $value ? $value : $key };
	my $wd = {
		active_ms => 2 * $H, sessions => 3,
		per_active_hour => 7.5, tokens_per_hour => 500,
		roles => [
			{ role => 'help_assistant', label => 'Guide', share => 70, tokens => 700, active_ms => $H, cost => 21, per_active_hour => 21 },
			{ role => 'eval_assistant', label => 'Evaluation', share => 30, tokens => 300, active_ms => 0 },
		],
	};
	my $active = &subs::ai_balance_active_html($wd, 'CAD');
	like $active, qr/class="cfg-note balance_active"/, 'the time-in-use line is drawn';
	like $active, qr/2 h in use .* 3 sessions/, 'with the span and how many sessions made it';
	like $active, qr/data-base-per-hour="7\.500000"/, 'the hourly rate carries its base amount';
	like $active, qr/7\.50 CAD per hour in use/, 'and reads in the series currency';
	like $active, qr/500 tokens per hour in use/, 'with the tokens per hour beside it';
	my $roles = &subs::ai_balance_roles_html($wd, 'CAD');
	like $roles, qr/Guide 70% .* 1 h .* 21\.00 CAD \(21\.00 CAD\/h\)/, 'a role shows its share, time and money';
	like $roles, qr/data-base-cost="21\.000000"/, 'with its base cost for the currency picker';
	like $roles, qr/Evaluation 30%/, 'and a role without a money split keeps its share';
	is &subs::ai_balance_active_html({ active_ms => 0 }, 'CAD'), '', 'no time in use draws nothing';
	is &subs::ai_balance_roles_html({ roles => [] }, 'CAD'), '', 'no roles draws nothing';
}

is &subs::ai_balance_role_label('help_assistant'), 'Guide', 'a known role reads as its app';
is &subs::ai_balance_role_label('coding_assistant'), 'Coding', 'the coding agent keeps its name';
is &subs::ai_balance_role_label('weird_assistant'), 'Weird', 'an unknown role is tidied up';
is &subs::ai_balance_role_label(''), 'Other', 'a call that did not say who asked is Other';

# ---- the alert thresholds ---------------------------------------------------
{
	no warnings 'redefine';
	local *subs::crypto_report_currency = sub { 'USD' };
	local *subs::exchange_rate = sub { 1 };
	local *subs::ai_spend_since = sub { undef };
	local *subs::ai_spend_buckets = sub { {} };
	local *subs::ai_spend_roles = sub { {} };
	local *subs::ai_spend_sessions = sub { {} };
	local *subs::ui = sub { return $_[0] };
	local *subs::random_string_creator = sub { 'alertuuid' };
	my $prune_days;
	local *subs::ai_spend_prune = sub { $prune_days = $_[0]; return 1 };
	my $alert_report = {
		at => $now,
		rows => [ { provider => 'deepseek', label => 'DeepSeek', available => 90, currency => 'USD' } ],
		history => { deepseek => [
			{ t => $now - 3 * $H, v => 100 },
			{ t => $now - 2 * $H, v => 95 },
			{ t => $now - 1 * $H, v => 90 },
			{ t => $now,          v => 90 },
		] },
	};
	my %setting = ( ai_alert_hour => '1', ai_alert_runway => '30' );
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		return $setting{ $args->{'setting'} };
	};
	my $check = &subs::ai_alert_check($alert_report, $now);
	is scalar @{ $check->{'fired'} }, 2, 'a low limit fires both the hour and the runway';
	my ($hour_alert) = grep { $_->{'kind'} eq 'hour' } @{ $check->{'fired'} };
	my ($runway_alert) = grep { $_->{'kind'} eq 'runway' } @{ $check->{'fired'} };
	ok $hour_alert, 'the hour is judged on the last complete bar';
	cmp_ok abs($hour_alert->{'amount'} - (5 * 800 / 3600)), '<', 0.001,
		'with the money spread into that hour';
	ok $runway_alert, 'and the runway on the day window';
	cmp_ok $runway_alert->{'days'}, '<', 30, 'under the limit set';

	# A standing condition writes once, not on every turn.
	my (%cached, @inserted);
	local *subs::cache_get = sub { my ($args) = @_; return $cached{ $args->{'subcontext'} } };
	local *subs::cache_set = sub { my ($args, $value) = @_; $cached{ $args->{'subcontext'} } = $value; return 1 };
	local *subs::db_insert = sub { push @inserted, $_[1]; return 1 };
	my $tick = &subs::ai_alert_tick($alert_report, $now);
	is scalar @{ $tick->{'written'} }, 2, 'both crossings write a note';
	is $prune_days, 365, 'the alert turn keeps a year of ledger rows';
	is $inserted[0]->{'app'}, 'handbook', 'into the Handbook';
	like $inserted[0]->{'text'}, qr/DeepSeek/, 'naming the account';
	my $again = &subs::ai_alert_tick($alert_report, $now);
	is scalar @{ $again->{'written'} }, 0, 'a standing condition writes nothing more';
	is scalar @inserted, 2, 'so no duplicate notes land';

	# A blank box is off.
	%setting = ();
	my $off = &subs::ai_alert_check($alert_report, $now);
	is scalar @{ $off->{'fired'} }, 0, 'no thresholds means nothing to report';
}

# ---- the synced reading: report, merge and the elected reader --------------
# The reading moved out of the machine-local cache (which gb's forbidden list
# keeps off the sync) and into one synced row, written by one elected reader.
# These pin the report's table-first read and its legacy fallback, the pure
# history merge, and the election and four-minute guard around the read.

# The report reads the fixed-uuid row first, and only falls back to the old
# cache when the row is missing or not the shape the chart expects.
{
	no warnings 'redefine';
	my $doc = {
		at => $now,
		rows => [ { provider => 'deepseek', label => 'DeepSeek', available => 70, currency => 'USD' } ],
		history => { deepseek => [ { t => $now, v => 70, c => 'USD' } ] },
	};
	local *subs::db_select_simple = sub { FakeSince->new([ { data => encode_json($doc) } ]) };
	local *subs::cache_get = sub { undef };
	my $r = &subs::ai_balance_report();
	is $r->{'at'}, $now, 'the report reads the synced row';
	is $r->{'rows'}->[0]->{'provider'}, 'deepseek', 'with its rows';
	is $r->{'history'}->{'deepseek'}->[0]->{'v'}, 70, 'and its history';
}
{
	no warnings 'redefine';
	# A row whose data will not decode, or that is not the chart's shape, is not
	# read; the machine's old cache is still a usable answer.
	local *subs::db_select_simple = sub { FakeSince->new([ { data => 'not json{' } ]) };
	local *subs::cache_get = sub { return { at => $now - 1000, rows => [ { provider => 'deepseek', available => 60 } ], history => { deepseek => [] } } };
	my $r = &subs::ai_balance_report();
	is $r->{'at'}, $now - 1000, 'an unreadable row falls back to the legacy cache';
}
{
	no warnings 'redefine';
	# Valid JSON but rows is not an array: still not the chart's shape.
	local *subs::db_select_simple = sub { FakeSince->new([ { data => '{"at":1,"rows":{},"history":{}}' } ]) };
	local *subs::cache_get = sub { undef };
	is_deeply &subs::ai_balance_report(), { at => 0, rows => [], history => {} },
		'nothing stored reads as an empty report';
}

# The merge appends a fresh numeric reading, replaces a point made within the
# same five minutes, thins old points, drops a provider that left, and unions
# the old cache history without doubling a minute.
{
	no warnings 'redefine';
	local *subs::cache_get = sub { undef };
	my $cur = { at => $now - 600_000, history => { deepseek => [ { t => $now - 600_000, v => 100, c => 'USD' } ] } };
	my $rows = [ { provider => 'deepseek', label => 'DeepSeek', available => 90, currency => 'USD' } ];
	my $h = &subs::ai_balance_merge($cur, $rows, $now);
	is scalar @{ $h->{'deepseek'} }, 2, 'a fresh reading appends a point';
	is $h->{'deepseek'}->[-1]->{'v'}, 90, 'with the new balance';
	is $h->{'deepseek'}->[-1]->{'t'}, $now, 'at the reading time';
	is scalar @{ $cur->{'history'}->{'deepseek'} }, 1, 'without editing the input history';
}
{
	no warnings 'redefine';
	local *subs::cache_get = sub { undef };
	my $cur = { at => $now, history => { deepseek => [ { t => $now, v => 100, c => 'USD' } ] } };
	my $rows = [ { provider => 'deepseek', available => 85, currency => 'USD' } ];
	my $h = &subs::ai_balance_merge($cur, $rows, $now);
	is scalar @{ $h->{'deepseek'} }, 1, 'a reading seconds later replaces the last point';
	is $h->{'deepseek'}->[0]->{'v'}, 85, 'with the newer balance';
}
{
	no warnings 'redefine';
	local *subs::cache_get = sub { undef };
	# Ten points inside one hour, older than a day but inside the week: one kept.
	my $base = $aligned - 30 * $H;
	my @dense = map { { t => $base + $_ * 60_000, v => 100 - $_, c => 'USD' } } ( 0 .. 9 );
	my $cur = { history => { deepseek => \@dense } };
	my $rows = [ { provider => 'deepseek', available => 90, currency => 'USD' } ];
	my $h = &subs::ai_balance_merge($cur, $rows, $now);
	is scalar @{ $h->{'deepseek'} }, 2, 'points older than a day thin to one an hour, plus the new reading';
	is $h->{'deepseek'}->[0]->{'v'}, 100, 'keeping the first point in the hour';
}
{
	no warnings 'redefine';
	local *subs::cache_get = sub { undef };
	my $cur = { history => {
		deepseek => [ { t => $now - 600_000, v => 1, c => 'USD' } ],
		openrouter => [ { t => $now - 600_000, v => 2, c => 'USD' } ],
	} };
	my $rows = [ { provider => 'deepseek', available => 3, currency => 'USD' } ];
	my $h = &subs::ai_balance_merge($cur, $rows, $now);
	ok !exists $h->{'openrouter'}, 'a provider no longer registered loses its line';
	ok exists $h->{'deepseek'}, 'and the listed one is kept';
}
{
	no warnings 'redefine';
	# The old cache's dense year is unioned in, but a minute held twice keeps the
	# current reading rather than drawing a second point.
	my $legacy_hist = { deepseek => [
		{ t => $now - 400 * $H, v => 50, c => 'USD' },
		{ t => $now - 600_000, v => 95, c => 'USD' },
	] };
	local *subs::cache_get = sub { return { at => $now, rows => [], history => $legacy_hist } };
	my $cur = { history => { deepseek => [ { t => $now - 600_000, v => 100, c => 'USD' } ] } };
	my $rows = [ { provider => 'deepseek', available => 90, currency => 'USD' } ];
	my $h = &subs::ai_balance_merge($cur, $rows, $now);
	my ($old) = grep { $_->{'t'} == $now - 400 * $H } @{ $h->{'deepseek'} };
	ok $old, 'the legacy cache history is unioned in';
	is $old->{'v'}, 50, 'with its old value';
	is scalar( grep { $_->{'t'} == $now - 600_000 } @{ $h->{'deepseek'} } ), 1, 'a minute held twice is not doubled';
	my ($dup) = grep { $_->{'t'} == $now - 600_000 } @{ $h->{'deepseek'} };
	is $dup->{'v'}, 100, 'and keeps the current reading';
}

# A machine with only some keys, or none on a manual read, must not erase the
# providers it could not refresh; the fresh rows win and the registry orders them.
{
	no warnings 'redefine';
	local *subs::ai_providers = sub { [ { id => 'deepseek', label => 'DeepSeek' }, { id => 'openrouter', label => 'OpenRouter' } ] };
	my $old = [
		{ provider => 'openrouter', label => 'OpenRouter', available => 40, currency => 'USD' },
		{ provider => 'deepseek',   label => 'DeepSeek',   available => 60, currency => 'USD' },
	];
	my $new = [ { provider => 'deepseek', label => 'DeepSeek', available => 55, currency => 'USD' } ];
	my $rows = &subs::ai_balance_rows_merge($old, $new);
	is scalar @{$rows}, 2, 'the provider this machine did not read is kept';
	is $rows->[0]->{'provider'}, 'deepseek', 'the registry orders the rows';
	is $rows->[0]->{'available'}, 55, 'and the fresh reading wins';
	is $rows->[1]->{'provider'}, 'openrouter', 'with the unread provider after it';
	is_deeply &subs::ai_balance_rows_merge(undef, []), [], 'no rows on either side is an empty list';
}

# ---- the shared reading's history is unioned on sync ------------------------
is &subs::ai_balance_thin_key($now - 60_000, $now), undef,
	'a point inside the last day is kept at its own instant';
is &subs::ai_balance_thin_key($now - 25 * $H, $now), 'h' . int(($now - 25 * $H) / 3600000),
	'a point in the last week keeps one an hour';
is &subs::ai_balance_thin_key($now - 8 * 24 * $H, $now), 't' . int(($now - 8 * 24 * $H) / 10800000),
	'a point older than a week keeps one per three hours';
is &subs::ai_balance_thin_key($now - 40 * 24 * $H, $now), 'd' . int(($now - 40 * 24 * $H) / 86400000),
	'and an old one keeps one a day';

# A peer with a day another machine actually sampled fills the gap the local
# row has, one point per reading hour, and leaves the local points untouched.
{
	my @local = ( { t => $now - 72 * $H, v => 100 }, { t => $now, v => 70 } );
	my @peer;
	push @peer, { t => $now - 60 * $H + $_ * $H, v => 90 - $_ } for ( 0 .. 23 );
	my $local = { at => $now, history => { deepseek => \@local } };
	my $peer  = { at => $now - 1000, history => { deepseek => \@peer } };
	my ($merged, $changed) = &subs::ai_balance_reading_union($local, $peer, $now);
	ok $changed, 'a peer point in an unread hour changes the row';
	is scalar @{ $merged->{'history'}{'deepseek'} }, 2 + 24, 'the gap gains one point per hour';
	my $dupe = 0;
	my %key;
	for my $pt ( @{ $merged->{'history'}{'deepseek'} } ) {
		my $k = &subs::ai_balance_thin_key($pt->{'t'}, $now);
		$dupe++ if defined $k && $key{$k}++;
	}
	is $dupe, 0, 'and no thinning bucket is counted twice';
	ok scalar( grep { $_->{'t'} == $now - 72 * $H } @{ $merged->{'history'}{'deepseek'} } ),
		'the local point on the far side of the gap survives';
}

# A peer's denser copy of hours the local row already covers adds nothing, so
# the two machines settle instead of trading points back and forth.
{
	my @local = map { { t => $now - 50 * $H + $_ * $H, v => 90 - $_ } } ( 0 .. 9 );
	my @peer;
	for my $i ( 0 .. 9 ) { for my $m ( 0, 20, 40 ) { push @peer, { t => $now - 50 * $H + $i * $H + $m * 60_000, v => 1 }; } }
	my $local = { at => $now, history => { deepseek => \@local } };
	my $peer  = { at => $now, history => { deepseek => \@peer } };
	my ($merged, $changed) = &subs::ai_balance_reading_union($local, $peer, $now);
	ok !$changed, 'a denser copy of covered hours changes nothing';
	is scalar @{ $merged->{'history'}{'deepseek'} }, scalar @local, 'and adds no point';
}

# Two points the local row already holds in one bucket are kept: the union only
# adds to the local row, it never thins it.
{
	my $local = { at => $now, history => { deepseek => [
		{ t => $now - 50 * $H, v => 1 }, { t => $now - 50 * $H + 60_000, v => 2 },
	] } };
	my $peer = { at => $now, history => { deepseek => [] } };
	my ($merged) = &subs::ai_balance_reading_union($local, $peer, $now);
	is scalar @{ $merged->{'history'}{'deepseek'} }, 2, 'both local points in one bucket survive a peer pull';
}

# The same instant is not doubled, and the newer reading supplies the metadata.
{
	my $local = { at => $now - 5000, history => { deepseek => [ { t => $now - $H, v => 10 } ] } };
	my $peer  = { at => $now, rows => [ { provider => 'deepseek', available => 9 } ],
		history => { deepseek => [ { t => $now - $H, v => 10 } ] } };
	my ($merged, $changed) = &subs::ai_balance_reading_union($local, $peer, $now);
	ok $changed, 'a newer reading time is a change';
	is scalar @{ $merged->{'history'}{'deepseek'} }, 1, 'the shared instant is not doubled';
	is $merged->{'at'}, $now, 'and the newer reading time is taken';
is ref $merged->{'rows'}, 'ARRAY', 'with its rows';
}

# The codebase-growth points unite the same way, so a reader that changes
# machine keeps the counts the other machine recorded.
{
my $local = { at => $now, code => { at => $now, points => [ { t => $now - 2 * $H, v => 100 } ] } };
my $peer  = { at => $now - 1000, code => { at => $now - $H, points => [ { t => $now - $H, v => 150 } ] } };
my ($merged, $changed) = &subs::ai_balance_reading_union($local, $peer, $now);
ok $changed, 'a peer count in a gap changes the row';
is scalar @{ $merged->{'code'}{'points'} }, 2, 'and both counts survive';
is $merged->{'code'}{'points'}[0]{'v'}, 100, 'the older point first';
is $merged->{'code'}{'points'}[1]{'v'}, 150, 'and the peer point beside it';
is $merged->{'code'}{'at'}, $now, 'the newest count instant wins';
}

my ($malformed) = &subs::ai_balance_reading_union('not json', '{}', $now);
ok !defined $malformed, 'malformed data is left to the plain merge';
{
	my $local = { at => $now, history => { deepseek => [ { t => $now - $H, v => 10 } ] } };
	my $peer  = { at => $now, history => { deepseek => [ { t => $now - 2 * $H, v => 11 } ] } };
	my ($once) = &subs::ai_balance_reading_union($local, $peer, $now);
	my (undef, $again) = &subs::ai_balance_reading_union($once, $peer, $now);
	ok !$again, 'uniting the same peer again changes nothing';
}

# A provider whose balance could not be read this time keeps the last figure it
# did report, marked stale, rather than being blanked to "no balance API". A
# provider that has never reported a balance has no point to fall back to, and a
# fresh reading is left alone. The carried-forward figure is a display value, so
# the merge must not record it as a new sample at this instant.
{
	no warnings 'redefine';
	local *subs::cache_get = sub { undef };
	my $history = {
		ollama => [ { t => $now - 60_000, v => 12.5, c => 'USD' }, { t => $now - 30_000, v => 12.4, c => 'USD' } ],
		groq   => [],
	};
	my $rows = [
		{ provider => 'ollama',   label => 'Ollama (local)', available => undef, currency => undef, note => 'no balance API' },
		{ provider => 'groq',     label => 'Groq',           available => undef, currency => undef, note => 'no balance API' },
		{ provider => 'deepseek', label => 'DeepSeek',       available => 3.5,   currency => 'USD' },
	];
	my $filled = &subs::ai_balance_fill_last_known($rows, $history);
	is $filled->[0]->{'available'}, 12.4, 'a failed read keeps the last known balance';
	is $filled->[0]->{'currency'}, 'USD', 'with the currency it was read in';
	ok $filled->[0]->{'stale'}, 'and is marked stale';
	is $filled->[0]->{'known_at'}, $now - 30_000, 'carrying the time it was read';
	is $filled->[0]->{'note'}, 'no balance API', 'while keeping the reason it could not be read';
	ok !defined $filled->[1]->{'available'}, 'a provider that never reported a balance keeps no figure';
	ok !$filled->[1]->{'stale'}, 'and is not marked stale';
	is $filled->[2]->{'available'}, 3.5, 'a fresh reading is left untouched';
	ok !$filled->[2]->{'stale'}, 'and is not marked stale';
	is_deeply &subs::ai_balance_fill_last_known([], undef), [], 'no history leaves the rows alone';
}
{
	no warnings 'redefine';
	local *subs::cache_get = sub { undef };
	my $cur = { history => { ollama => [ { t => $now - 600_000, v => 12.4, c => 'USD' } ] } };
	my $rows = [ { provider => 'ollama', label => 'Ollama (local)', available => 12.4, currency => 'USD', stale => 1, known_at => $now - 600_000 } ];
	my $h = &subs::ai_balance_merge($cur, $rows, $now);
	is scalar @{ $h->{'ollama'} }, 1, 'a carried-forward figure draws no new sample';
	is $h->{'ollama'}->[-1]->{'t'}, $now - 600_000, 'leaving the last real reading where it was';
}

# The refresh elects one reader. A peer elected means this machine does no read;
# this machine elected means it captures, but not more than every four minutes.
{
	no warnings 'redefine';
	my $captured = 0;
	local *crew::elect = sub { 'peer-signatorial' };
	local *subs::ai_house_me = sub { 'my-signatorial' };
	local *subs::ai_balance_capture = sub { $captured++; return { at => $now, read => 0 } };
	local *subs::ai_balance_report = sub { { at => 0, rows => [], history => {} } };
	local *subs::rightNow = sub { $now };
	is &subs::ai_balance_refresh(), 0, 'a peer elected as reader means this machine does nothing';
	is $captured, 0, 'and makes no reading';
}
{
	no warnings 'redefine';
	my $captured = 0;
	local *crew::elect = sub { 'my-signatorial' };
	local *subs::ai_house_me = sub { 'my-signatorial' };
	local *subs::ai_balance_capture = sub { $captured++; return { at => $now, read => 3 } };
	local *subs::ai_balance_report = sub { { at => 0, rows => [], history => {} } };
	local *subs::rightNow = sub { $now };
	is &subs::ai_balance_refresh(), 1, 'the elected reader does a reading';
	is $captured, 1, 'by calling ai_balance_capture once';
}
{
	no warnings 'redefine';
	my $captured = 0;
	local *crew::elect = sub { 'my-signatorial' };
	local *subs::ai_house_me = sub { 'my-signatorial' };
	local *subs::ai_balance_capture = sub { $captured++ };
	local *subs::ai_balance_report = sub { { at => $now - 60_000, rows => [], history => {} } };
	local *subs::rightNow = sub { $now };
	is &subs::ai_balance_refresh(), 0, 'a reading under four minutes old is not repeated';
	is $captured, 0, 'so no second reading is made';
}
{
	no warnings 'redefine';
	my $captured = 0;
	local *crew::elect = sub { 'my-signatorial' };
	local *subs::ai_house_me = sub { 'my-signatorial' };
	local *subs::ai_balance_capture = sub { $captured++ };
	local *subs::ai_balance_report = sub { { at => $now - 5 * 60 * 1000, rows => [], history => {} } };
	local *subs::rightNow = sub { $now };
	is &subs::ai_balance_refresh(), 1, 'a reading older than four minutes is refreshed';
	is $captured, 1, 'by one new reading';
}
{
	no warnings 'redefine';
	my $captured = 0;
	# No elector (crew::elect is undefined here): the eval yields undef, so no
	# machine reads rather than every peer fanning the read back out.
	local *subs::ai_house_me = sub { 'my-signatorial' };
	local *subs::ai_balance_capture = sub { $captured++ };
	local *subs::rightNow = sub { $now };
	is &subs::ai_balance_refresh(), 0, 'no elector means no machine reads';
	is $captured, 0, 'and nothing is captured';
}

# A fresh reading is pushed to every open WebUI, so a Cost pill left open can
# redraw without a press. The frame names the instant the reading was taken.
{
	no warnings 'redefine';
	my @frames;
	local *Websocket::send = sub { push @frames, [@_]; return 1 };
	is &subs::ai_balance_push($now), 1, 'a balance push answers';
	is scalar @frames, 1, 'and sends one frame';
	is $frames[0]->[0], 'server', 'on the server channel every open window keeps';
	is ref $frames[0]->[1], 'HASH', 'as a JSON-ready message';
	is $frames[0]->[1]->{'ai_balance_at'}, $now, 'naming the instant the reading was taken';
}
{
	my $ai3 = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Ai3.pm");
	like $ai3, qr/&ai_balance_push\(\$now\);/, 'a capture pushes the reading it just wrote';
}
{
	my $part17 = read_file("$FindBin::Bin/../lib/JawnOS/Manager/Part17.pm");
	like $part17, qr/ai_balance_reading_union/, 'a peer pull unions the shared balance history';
	like $part17, qr/\$q eq 'ai_balance_reading'/, 'for the one balance reading row';
}

# ---- codebase growth --------------------------------------------------------
# The same synced reading carries the authored line count. The count script is
# the one the QA night runs, thinned like the balance history, and drawn as a
# line with a bar per clock unit for the net change.
my $loc_json = '{"total":{"files":2692,"lines":996442,"code":796792}}';
my $count = &subs::ai_code_parse($loc_json);
is $count->{'code'}, 796792, 'the authored line count is read';
is $count->{'files'}, 2692, 'with the file total';
ok !defined &subs::ai_code_parse('not json'), 'a broken count is no point';

my $code_point = &subs::ai_code_point($count, $now, " 3b849229b\n", 1);
is $code_point->{'t'}, $now, 'a point carries its instant';
is $code_point->{'v'}, 796792, 'and its count';
is $code_point->{'f'}, 2692, 'and the files it found';
is $code_point->{'sha'}, '3b849229b', 'the commit is named, whitespace stripped';
is $code_point->{'dirty'}, 1, 'and a dirty checkout is marked';

my $merged = &subs::ai_code_merge([ { t => $now - 10 * $M, v => 100 } ], { t => $now, v => 200 }, $now);
is scalar @{$merged}, 2, 'a new count joins the history';
my $replaced = &subs::ai_code_merge([ { t => $now - $M, v => 100 } ], { t => $now, v => 200 }, $now);
is scalar @{$replaced}, 1, 'a count inside five minutes replaces the last point';
is $replaced->[0]{'v'}, 200, 'with the fresh figure';
my $aged = &subs::ai_code_merge([ { t => $now - 401 * 24 * $H, v => 1 } ], { t => $now, v => 2 }, $now);
is scalar @{$aged}, 1, 'nothing older than 400 days is kept';

# The QA night's long trend seeds the first chart, so months of counting show
# at once; a later line for one stamp wins, as the QA reader does.
my $seed_dir = File::Temp::tempdir(CLEANUP => 1);
my $seed_file = "$seed_dir/trend.jsonl";
write_file($seed_file, join('', map { encode_json($_) . "\n" } (
	{ stamp => '20261207T023656Z', authored_code => 796792, authored_files => 2692, sha => 'abc1234' },
	{ stamp => '20261208T023932Z', authored_code => 817152, authored_files => 2752 },
	{ stamp => '20261208T023932Z', authored_code => 817160, authored_files => 2753 },
	{ stamp => 'not-a-stamp', authored_code => 1 },
)) . "{not json}\n");
my $seed = &subs::ai_code_seed($seed_file);
is scalar @{$seed}, 2, 'the QA trend seeds one point per night';
is $seed->[0]{'v'}, 796792, 'oldest first';
is $seed->[1]{'v'}, 817160, 'a later line for one stamp wins';
is $seed->[1]{'f'}, 2753, 'with its file count';
is $seed->[0]{'sha'}, 'abc1234', 'and the commit it counted';
is_deeply &subs::ai_code_seed("$seed_dir/nowhere"), [], 'a machine with no trend seeds nothing';

my @growth = (
	{ t => $now - 2 * 24 * $H, v => 1000 },
	{ t => $now - 24 * $H,     v => 1400 },
	{ t => $now,               v => 1600 },
);
my $week = &subs::ai_code_window(\@growth, '1w', $now);
is $week->{'growth'}, 600, 'the window growth is the rise between its ends';
cmp_ok abs($week->{'per_day'} - 300), '<', 1, 'and the pace is scaled to a day';
is $week->{'code'}, 1600, 'the window keeps the newest count';

my $buckets = &subs::ai_code_buckets(\@growth, '1w', $now);
is $buckets->{'total'}, 600, 'the bars add up to the window change';
is $buckets->{'max_pos'}, 400, 'and the busiest gain sets the scale';
like &subs::ai_code_bars($buckets, 320, 48), qr/<svg class="balance_bars code_bars"/,
	'and the bars are drawn';

my @shrink = ( { t => $now - $H, v => 1000 }, { t => $now, v => 800 } );
my $down = &subs::ai_code_buckets(\@shrink, '1d', $now);
is $down->{'max_neg'}, 200, 'a deletion is a negative bar, not a zero';
my $down_svg = &subs::ai_code_bars($down, 320, 48);
like $down_svg, qr/class="loss"/, 'drawn below the zero line';
like $down_svg, qr/-200/, 'carrying what was removed';

my $code_chart = &subs::ai_code_chart({ code => { at => $now, points => \@growth } }, $now);
is_deeply $code_chart->{'windows_list'}, [ qw(1d 1w 1m 1y) ],
	'the growth chart offers day, week, month and year, not an hour';
is $code_chart->{'code'}, 1600, 'the chart names the newest count';
ok exists $code_chart->{'windows'}{'1w'}{'line'}, 'and carries a line per window';

{
	my $ai3 = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Ai3.pm");
	like $ai3, qr/scripts', 'loc\.pl'/, 'the balance reader counts with the QA line-count script';
	like $ai3, qr/&ai_code_refresh\(\)/, 'and samples it on the elected reader';
	like $ai3, qr/\$report\->\{'code'\} = \$cur->\{'code'\}/, 'a balance read carries the growth history through';
}

done_testing();
