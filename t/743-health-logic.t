# tests-for: lib/JawnOS/Domain/HealthLogic.pm lib/JawnOS/Controller/manager_health_app.pm
#            The Health derivation's pure fact builder and rule program: a low
#            day plus a demanding day with no rest yields suggest_rest; a rest
#            feeling suppresses it; three same-zone/kind experiences inside 72
#            hours yield recur; the demanding heuristic's closed sets and its
#            duration fallback; the derive wrapper reads stubbed DB/summary; and
#            the window's action passes health_logic to the page.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json);
use Time::Local qw(timegm);

require "$FindBin::Bin/../lib/JawnOS/Domain/Datalog.pm";
require "$FindBin::Bin/../lib/JawnOS/Domain/HealthLogic.pm";

my $now   = timegm(0, 0, 12, 8, 11, 126) * 1000;   # 2026-12-08 12:00 UTC
my $since = $now - 7 * 24 * 3600 * 1000;
my $day   = '2026-12-08';

sub has_term {
	my ($list, $want) = @_;
	my $key = join("\x1f", map { defined $_ ? "$_" : '' } @$want);
	for my $term ( @{ $list || [] } ) {
		return 1 if join("\x1f", map { defined $_ ? "$_" : '' } @$term) eq $key;
	}
	return 0;
}

sub derive_from {
	my ($facts) = @_;
	return &subs::datalog_eval(&subs::health_logic_program(), $facts, {});
}

# ------------------------------------------------------------ the day helper
is(&subs::_health_logic_day_of($now), $day, 'the default day is UTC YYYY-MM-DD');

# ------------------------------------- low + demanding + no rest -> suggest
my $facts = &subs::_health_logic_facts_from(
	[], [], { low => 1 },
	[ { app => 'work', start => $now - 3600 * 1000 } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(has_term($facts, [ 'mean_low', 'jon', $day ]), 'the low summary becomes a mean_low fact');
ok(has_term($facts, [ 'demanding', $day ]), 'a work event makes the day demanding');
ok(has_term($facts, [ 'day', $day ]), 'the window carries its day');

my $low = derive_from($facts);
ok($low->{ok}, 'the health program evaluates over the injected facts');
ok(has_term($low->{by_pred}{flat}, [ 'flat', 'jon', $day ]),
	'mean_low derives flat');
ok(has_term($low->{by_pred}{suggest_rest}, [ 'suggest_rest', 'jon', $day ]),
	'a flat, demanding day with no rest suggests rest');

# A long nap is rest/leisure, so its length cannot manufacture a demand.
my $long = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'nap', start => $now - 3 * 3600 * 1000, end => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(!has_term($long, [ 'demanding', $day ]), 'a long nap is not a demand');

# The Stage app's own sessions are demanding days too.
my $stage = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'stage', start => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(has_term($stage, [ 'demanding', $day ]), 'a stage event makes the day demanding');

# A short, ordinary event is not demanding.
my $short = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'coffee', start => $now - 60 * 1000, end => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(!has_term($short, [ 'demanding', $day ]), 'a short ordinary event is not demanding');

# Outside the two closed sets, a run of at least two hours is a demand - here
# measured by start/end...
my $ide = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'ide', start => $now - 2 * 3600 * 1000, end => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(has_term($ide, [ 'demanding', $day ]), 'a long ide event via start/end is demanding');

# ...and here by the stored duration when no end is present.
my $studio = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'studio', start => $now - 2 * 3600 * 1000, duration => 2 * 3600 * 1000 } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(has_term($studio, [ 'demanding', $day ]), 'a long studio event via duration is demanding');

# The rest/leisure set wins over duration even when the event is long.
my $video = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'video', start => $now - 3 * 3600 * 1000, end => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(!has_term($video, [ 'demanding', $day ]), 'a long video is not demanding');

# An app in neither set needs two hours to count; a short one does not.
my $unknown = &subs::_health_logic_facts_from(
	[], [], {}, [ { app => 'mystery', start => $now - 30 * 60 * 1000, end => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
ok(!has_term($unknown, [ 'demanding', $day ]), 'a short unknown app is not demanding');

# ----------------------------------------------- a rest feeling suppresses it
my $with_rest = &subs::_health_logic_facts_from(
	[ {
		person => 'jon', kind => 'tired', zone => '', intensity => 40,
		polarity => 30, ts => $now, subtype => 'rest',
	} ],
	[], { low => 1 }, [ { app => 'work', start => $now } ],
	{ now => $now, since => $since, person => 'jon' },
);
my $rest = derive_from($with_rest);
ok(has_term($rest->{by_pred}{rest_logged}, [ 'rest_logged', 'jon', $day ]),
	'a rest feeling becomes a rest_logged fact');
ok(!has_term($rest->{by_pred}{suggest_rest}, [ 'suggest_rest', 'jon', $day ]),
	'logged rest suppresses suggest_rest');
ok(has_term($with_rest, [ 'feel', 'jon', 'tired', 'none', 40, 30, $now, $day ]),
	'a feeling carries its kind, a none zone, numbers and day');

# ------------------------------------------------------------- recurrence
my @experiences = (
	{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now - 2 * 3600 * 1000 },
	{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now - 1 * 3600 * 1000 },
	{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now },
);
my $exp_facts = &subs::_health_logic_facts_from(
	[], \@experiences, {}, [], { now => $now, since => $since, person => 'jon' },
);
ok(has_term($exp_facts, [ 'exp', 'jon', 'chest', 'pain', 0.6, $now, $day ]),
	'an experience becomes an exp fact');
my $recur = derive_from($exp_facts);
ok(has_term($recur->{by_pred}{recur}, [ 'recur', 'jon', 'chest', 'pain', $day ]),
	'three experiences inside 72 hours derive recur');

my @far = (
	{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now - 80 * 3600 * 1000 },
	{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now - 40 * 3600 * 1000 },
	{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now },
);
my $far_facts = &subs::_health_logic_facts_from(
	[], \@far, {}, [], { now => $now, since => $since, person => 'jon' },
);
my $far = derive_from($far_facts);
ok(!has_term($far->{by_pred}{recur}, [ 'recur', 'jon', 'chest', 'pain', $day ]),
	'experiences spread beyond 72 hours do not recur');

# ------------------------------------------- the wrapper over the DB/summary
my $experiences_json = encode_json([
	map { { zone => 'chest', kind => 'pain', severity => 0.6, ts => $_->{ts} } } @experiences
]);
{
	no warnings 'redefine';
	local *subs::rightNow = sub { return $now };
	local *subs::health_subject = sub { return 'jon' };
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $experiences_json if ($o->{app} // '') eq 'health'
			&& ($o->{setting} // '') eq 'experiences';
		return '';
	};
	local *subs::health_prosody_summary = sub { return { n => 3, low => 1 } };
	local *subs::db_raw = sub {
		my ($sql) = @_;
		return [] if $sql =~ /pos = 'feel'/;
		return [ { app => 'work', timestamp => "$now", stop_timestamp => '', duration => '' } ];
	};

	my $derived = &subs::health_logic_derive({ since => $since, now => $now });
	ok($derived->{ok}, 'the derive wrapper reads the stub and evaluates');
	ok(has_term($derived->{suggest_rest}, [ 'suggest_rest', 'jon', $day ]),
		'the stubbed wrapper derives suggest_rest');
	ok(has_term($derived->{recur}, [ 'recur', 'jon', 'chest', 'pain', $day ]),
		'and the recurrence from the stored experiences');
	cmp_ok($derived->{steps}, '>', 0, 'the result reports its step count');

	my $explained = &subs::health_logic_explain('jon', { since => $since, now => $now });
	like($explained, qr/suggest rest on \Q$day\E/, 'the explanation names the rest suggestion');
	like($explained, qr/recurring pain in the chest/, 'the explanation names the recurrence');

	my $other = &subs::health_logic_explain('someone_else', { since => $since, now => $now });
	is($other, '', 'another person gets no explanation');
}

# ------------------------------------------------- the window passes it on
my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_health_app.pm");
my $start = index($controller, 'sub action_92311');
my $end   = index($controller, 'sub action_92315');
my $action = ($start >= 0 && $end > $start) ? substr($controller, $start, $end - $start) : '';
like($action, qr/health_logic\s*=>/, 'action_92311 passes health_logic to the page');
like($action, qr/health_logic_derive/, 'and computes it with health_logic_derive');
like($action, qr/\$permissive/, 'only behind the permissive gate');

done_testing();
