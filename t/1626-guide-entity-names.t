# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/GuidePeople.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/VoiceFunnel.pm
# covers:    nickname/diminutive name variants resolve to the same person
#           (Jim/Jimmy/Jimmie/James), exact names and taught aliases keep
#           working, two nickname matches at the same score stay ambiguous,
#           duplicate people rows for one app collapse to one deterministic
#           roster/resolver candidate without merging distinct same-name apps,
#           the People finder resolves Jimmy Eastman and reports same-name
#           ambiguity, and spoken history resolves Jimmy Eastman's own app
#           (not Al's larger log), asks on an ambiguous surname, and declines
#           an unknown name.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Time::Piece;
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-entity-names-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, stop_timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, notes text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (uuid text, name text, privilege text, status text, created text, ost text, server_time text, app text, roles text, pin_hash text, pin_salt text, pin_set_at text, till_token_hash text, till_token_at text)');
$db->query('create table roles (uuid text, name text, department text, permissions text, builtin integer, server_time text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
my $day    = 86400000;

my $set_n = 0;
sub setting {
	my ($app, $setting, $value, $server_time, $setting_device) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$setting, $value, $app, defined $setting_device ? $setting_device : $device, 'set-' . $set_n,
		defined $server_time ? $server_time : $now);
}

sub person_row {
	my ($app, $name, $uuid, $server_time) = @_;
	$db->query('insert into people (uuid, name, privilege, status, created, app, roles, server_time) values (?,?,?,?,?,?,?,?)',
		$uuid, $name, 'resident', 'active', $now, $app, '[]', defined $server_time ? $server_time : $now);
}

foreach my $app (qw(jim_eastman al_eastman eastman_one eastman_two bob_smith michael_jordan mike_jordan testing testing_two alex_morgan)) {
	setting($app, 'pos', 'person');
	setting($app, 'uuid', 'uuid-' . $app);
}
setting('anzupgo', 'pos', 'idea');

# Duplicate active people rows for one app: the newest row is the deterministic pick.
person_row('jim_eastman', 'Jim Eastman', 'p-jim', $now);
person_row('al_eastman', 'Al Eastman', 'p-al', $now);
# Two distinct apps that share the display name Eastman: neither may be picked.
person_row('eastman_one', 'Eastman', 'p-eastman-one', $now);
person_row('eastman_two', 'Eastman', 'p-eastman-two', $now);
person_row('bob_smith', 'Robert Smith', 'p-bob', $now);
person_row('michael_jordan', 'Michael Jordan', 'p-mj', $now);
person_row('mike_jordan', 'Mike Jordan', 'p-mike', $now);
person_row('testing', 'Testing Old', 'p-testing-old', $now - 1000);
person_row('testing', 'Testing', 'p-testing', $now);
person_row('testing', 'Testing Dup', 'p-testing-dup', $now - 2000);
# A distinct app with the same display name stays a second person.
person_row('testing_two', 'Testing', 'p-testing-two', $now);
person_row('alex_morgan', 'Alex Morgan', 'p-alex', $now);

# Appointment logs for the spoken history answer: Jim has two rows, Al has
# many more and a newer latest row. Jimmy's own name must still pick Jim.
my $jim_last = $now - 5 * $day;
my $al_last  = $now - 1 * $day;
my $appt_n   = 0;
sub appointment_row {
	my ($app, $type, $timestamp, $duration, $notes) = @_;
	$appt_n++;
	$db->query('insert into appointments (uuid, app, type, timestamp, duration, notes, server_time) values (?,?,?,?,?,?,?)',
		'appt-' . $appt_n, $app, $type, $timestamp, $duration, $notes, $timestamp);
}
appointment_row('jim_eastman', 'start', $now - 30 * $day, undef, 'saw Jim Eastman');
appointment_row('jim_eastman', 'start', $jim_last, undef, 'saw Jim Eastman again');
for my $n (1 .. 10) {
	appointment_row('al_eastman', 'start', $now - (40 - $n) * $day, undef, 'Al Eastman visit');
}
appointment_row('al_eastman', 'start', $al_last, undef, 'Al Eastman latest');

# Existing aliases keep working beside variants.
setting('jim_eastman', 'aka', 'JE,Jimbo');
setting('__president', 'aliases', encode_json({
	jsm => { kind => 'person', app => 'jim_eastman', uuid => 'p-jim', name => 'Jim Eastman' },
}), undef, 'all');

is_deeply(
	[ &subs::guide_name_variants('Jimmy Eastman') ],
	[ 'jimmyeastman', 'jameseastman' ],
	'guide_name_variants returns the literal and canonical token forms',
);
is(
	&subs::guide_name_variants('Jim Eastman')->[1],
	&subs::guide_name_variants('Jimmie Eastman')->[1],
	'nickname and canonical spellings share a canonical variant',
);

my $r = &subs::guide_resolve_target('Jimmy Eastman', kind => 'person');
ok($r->{'ok'}, 'Jimmy Eastman resolves');
is($r->{'target'}->{'app'} // '', 'jim_eastman', 'to the Jim Eastman person app');
isnt($r->{'target'}->{'app'} // '', 'al_eastman', 'never to Al Eastman');
cmp_ok($r->{'target'}->{'score'} // 0, '>=', 60, 'at a strong score');

$r = &subs::guide_resolve_target('Al Eastman', kind => 'person');
ok($r->{'ok'}, 'Al Eastman resolves');
is($r->{'target'}->{'app'} // '', 'al_eastman', 'to the Al Eastman person app');

$r = &subs::guide_resolve_target('Jam Eastman', kind => 'person');
ok(!$r->{'ok'}, 'Jam Eastman is a near miss and is not silently resolved');
is($r->{'reason'} // '', 'ambiguous', 'the near miss is reported as ambiguous');
$r = &subs::guide_resolve_target('Jim Eastmn', kind => 'person');
ok(!$r->{'ok'}, 'a near miss still asks without allow_near');
$r = &subs::guide_resolve_target('Jim Eastmn', kind => 'person', allow_near => 1);
ok($r->{'ok'}, 'a lookup that only reads a name back may accept one clear near name');
is($r->{'target'}->{'app'} // '', 'jim_eastman', 'and resolves to the right person');
is($r->{'candidates'}->[0]->{'app'} // '', 'jim_eastman', 'with Jim Eastman offered first as the likely correction');

foreach my $name ('jim eastman', 'jimmy eastman', 'jimmie eastman', 'james eastman') {
	my $hit = &subs::guide_resolve_target($name, kind => 'person');
	ok($hit->{'ok'}, "$name resolves");
	is($hit->{'target'}->{'app'} // '', 'jim_eastman', "$name lands on Jim Eastman");
}

$r = &subs::guide_resolve_target('bobby smith', kind => 'person');
ok($r->{'ok'}, 'bobby smith resolves');
is($r->{'target'}->{'app'} // '', 'bob_smith', 'Bobby matches Robert');

$r = &subs::guide_resolve_target('Alex Morgan', kind => 'person');
ok($r->{'ok'}, 'exact Alex Morgan still resolves');
is($r->{'target'}->{'app'} // '', 'alex_morgan', 'exact canonical name picks Alex Morgan');

is(&subs::guide_name_sounds('anzupgo', 'Anzuko'), 2, 'the phonetic keys find Anzuko two sounds from anzupgo');
is(&subs::guide_name_sounds('anzupgo', 'ends up go'), 1, 'and ends up go one sound away');
is(&subs::guide_name_sounds('anzupgo', 'music'), undef, 'an unrelated app is not a sound-alike');

$r = &subs::guide_resolve_target('Anzuko', kind => 'app');
ok(!$r->{'ok'}, 'a sound-alike does not act on its own');
is($r->{'reason'} // '', 'ambiguous', 'it is offered as an ambiguous candidate');
is($r->{'candidates'}->[0]->{'app'} // '', 'anzupgo', 'with anzupgo offered first');

$r = &subs::guide_resolve_target('ends up go', kind => 'app');
ok(!$r->{'ok'}, 'a phrase mishearing is also only a candidate');
is($r->{'reason'} // '', 'ambiguous', 'with reason ambiguous');
is($r->{'candidates'}->[0]->{'app'} // '', 'anzupgo', 'ends up go offers anzupgo first');

$r = &subs::guide_resolve_target('JE', kind => '');
ok($r->{'ok'}, 'aka alias still resolves');
is($r->{'target'}->{'app'} // '', 'jim_eastman', 'aka lands on Jim Eastman');

$r = &subs::guide_resolve_target('jsm', kind => '');
ok($r->{'ok'}, '__president alias still resolves');
is($r->{'target'}->{'app'} // '', 'jim_eastman', '__president alias lands on Jim Eastman');

$r = &subs::guide_resolve_target('mikey jordan', kind => 'person');
ok(!$r->{'ok'}, 'two nickname matches at the same top score stay ambiguous');
is($r->{'reason'} // '', 'ambiguous', 'with reason ambiguous');
my @top = grep { ($_->{'score'} || 0) == ($r->{'candidates'}->[0]->{'score'} // -1) } @{ $r->{'candidates'} || [] };
is(scalar @top, 2, 'both Jordan people are tied at the top');

my $rows = &subs::_guide_people_rows();
my @testing = grep { ($_->{'app'} // '') =~ /^testing/ } @{ $rows || [] };
is(scalar @testing, 2, 'the roster keeps one row per Testing app (two distinct people)');
my @dupe_apps = grep { ($_->{'app'} // '') eq 'testing' } @testing;
is(scalar @dupe_apps, 1, 'duplicate people rows for one app collapse to one roster row');
is($dupe_apps[0]->{'uuid'} // '', 'p-testing', 'the newest active row is picked deterministically');
is($dupe_apps[0]->{'name'} // '', 'Testing', 'with its display name');

my $one = &subs::_guide_people_find_one('Testing');
is($one, undef, 'two distinct Testing people remain ambiguous for find_one');

my $amb = &subs::guide_resolve_target('Testing', kind => 'person');
ok(!$amb->{'ok'}, 'two distinct same-name construct apps stay ambiguous in the resolver');
is($amb->{'reason'} // '', 'ambiguous', 'resolver reports ambiguous');
is_deeply(
	[ sort map { $_->{'app'} } @{ $amb->{'candidates'} || [] } ],
	[ 'testing', 'testing_two' ],
	'duplicate people rows for testing collapse to one candidate per app, both kept',
);

# Two distinct people named Eastman are ambiguous with both candidates, never a
# silent pick.
my $eastmans = &subs::guide_resolve_target('Eastman', kind => 'person');
ok(!$eastmans->{'ok'}, 'two distinct Eastman people are ambiguous');
is($eastmans->{'reason'} // '', 'ambiguous', 'Eastman ambiguity is reported');
my @eastman_all = sort map { $_->{'app'} } @{ $eastmans->{'candidates'} || [] };
ok((grep { $_ eq 'eastman_one' } @eastman_all), 'Eastman candidate one is listed');
ok((grep { $_ eq 'eastman_two' } @eastman_all), 'Eastman candidate two is listed');
my $top_score = $eastmans->{'candidates'}->[0]->{'score'} // -1;
my @eastman_top = sort map { $_->{'app'} } grep { ($_->{'score'} // -1) == $top_score } @{ $eastmans->{'candidates'} || [] };
is_deeply(\@eastman_top, [ 'eastman_one', 'eastman_two' ], 'both Eastman people tie at the top');

# The People finder/answer uses the same nickname variants and ambiguity.
my @jim_hits = &subs::_guide_people_find_rows($rows, 'Jimmy Eastman');
is(scalar @jim_hits, 1, '_guide_people_find_rows finds one Jimmy Eastman');
is($jim_hits[0]->{'app'} // '', 'jim_eastman', 'and it is the Jim Eastman app');
is($jim_hits[0]->{'uuid'} // '', 'p-jim', 'with Jim\'s own uuid');
my $jim_answer = &subs::guide_people_answer({ mode => 'person', name => 'Jimmy Eastman' });
ok($jim_answer && $jim_answer->{'ok'}, 'guide_people_answer handles Jimmy Eastman');
like($jim_answer->{'speech'} // '', qr/^Jim Eastman is /, 'answering about Jim Eastman');
unlike($jim_answer->{'speech'} // '', qr/Al Eastman/, 'never about Al Eastman');

my @testing_hits = &subs::_guide_people_find_rows($rows, 'Testing');
is(scalar @testing_hits, 2, '_guide_people_find_rows returns both same-named Testing people');
is_deeply(
	[ sort map { $_->{'app'} } @testing_hits ],
	[ 'testing', 'testing_two' ],
	'and keeps the distinct apps separate',
);
my $amb_answer = &subs::guide_people_answer({ mode => 'person', name => 'Testing' });
ok($amb_answer && $amb_answer->{'ok'}, 'guide_people_answer reports same-name ambiguity cleanly');
like($amb_answer->{'speech'} // '', qr/Which one did you mean\?/, 'asking which Testing was meant');
my $eastman_answer = &subs::guide_people_answer({ mode => 'person', name => 'Eastman' });
like($eastman_answer->{'speech'} // '', qr/Which one did you mean\?/, 'and which Eastman was meant');

# ------------------------------------------------------------ history path
{
	local *subs::rightNow = sub { return $now };
	local *Manager::help_app_visible = sub { return 1 };
	local *subs::appointment_private_now = sub { return 0 };
	local *subs::private_reachable_now = sub { return 0 };
	local *subs::private_revealed = sub { return 0 };
	require 'JawnOS/Domain/VoiceFunnel.pm';

	my $when_text = sub {
		my ($ms) = @_;
		my $s = localtime($ms / 1000)->strftime('%A %B %d, %Y at %I:%M%p');
		$s =~ s/\b0(\d):/$1:/;
		$s =~ s/(\d)([AP]M)\b/$1 $2/;
		return $s;
	};

	my $hist = &subs::voice_funnel_history_answer('when did i last see jimmy eastman', { chip_id => 'x' });
	ok($hist && $hist->{'handled'}, 'history answers when did i last see jimmy eastman');
	is($hist->{'kind'} // '', 'history', 'as a history answer');
	is($hist->{'app'} // '', 'jim_eastman', 'using the resolved Jim Eastman app');
	is($hist->{'which'} // '', 'last', 'for the last visit');
	like($hist->{'speech'} // '', qr/^You last saw Jim Eastman on /, 'the speech names Jim Eastman');
	like($hist->{'speech'} // '', qr/\Q@{[ $when_text->($jim_last) ]}\E/, 'using Jim\'s latest row');
	unlike($hist->{'speech'} // '', qr/\Q@{[ $when_text->($al_last) ]}\E/, 'not Al Eastman\'s newer row despite more rows');

	my $amb_hist = &subs::voice_funnel_history_answer('when did i last see eastman', { chip_id => 'x' });
	ok($amb_hist && $amb_hist->{'handled'}, 'ambiguous eastman history is handled with a question');
	is($amb_hist->{'kind'} // '', 'history', 'as a history answer');
	ok(!defined $amb_hist->{'app'}, 'no app is picked by record count for ambiguous eastman');
	like($amb_hist->{'speech'} // '', qr/Which one did you mean/, 'asking which Eastman was meant');
	is_deeply(
		[ sort map { $_->{'app'} // '' } @{ $amb_hist->{'candidates'} || [] } ],
		[ 'eastman_one', 'eastman_two' ],
		'offering both Eastman candidates',
	);

	my $unknown_hist = &subs::voice_funnel_history_answer('when did i last see nobody nowhere', { chip_id => 'x' });
	ok(!defined $unknown_hist, 'an unknown history name returns undef');

	# The recall time-with-person read uses the same resolver: Jim's own
	# duration is summed, Al's larger row is never included, and the near miss
	# declines instead of guessing Jim.
	# Close the two older open Jim starts first so only the new duration falls
	# inside today; the older rows are history visits, not running sessions.
	appointment_row('jim_eastman', 'stop', $now - 29 * $day, '-1000', 'close old Jim start');
	appointment_row('jim_eastman', 'stop', $now - 4 * $day, '-1000', 'close later Jim start');
	appointment_row('jim_eastman', 'stop', $now - 3600000, '-7200000', 'Jim focused session');
	appointment_row('al_eastman', 'stop', $now - 1800000, '-10800000', 'Al longer session');
	require 'JawnOS/Domain/Recall.pm';
	my $recall = &subs::voice_recall_answer('how much time have i spent with jim eastman today', { chip_id => 'x' });
	ok($recall && $recall->{'handled'}, 'the recall time-with-person question answers');
	is($recall->{'mode'} // '', 'time', 'in time mode');
	is($recall->{'seconds'} // -1, 7200, 'totalling Jim\'s own appointment duration only');
	is($recall->{'person'} // '', 'jim_eastman', 'and naming Jim Eastman as the person');
	is($recall->{'speech'}, 'You spent 2 hours with Jim Eastman today.', 'speaking with, not on');
	my $recall_jam = &subs::voice_recall_answer('how much time have i spent with jam eastman today', { chip_id => 'x' });
	ok(!defined $recall_jam, 'the Jam Eastman near miss declines rather than guessing');

	my $rule = &subs::guide_turn_action_rule({ question => 'How much time have I spent with Jim Eastman this year?' });
	is($rule->{'action'} // '', 'recall', 'the Guide rule fast-routes a clear time-with-person question');
	is($rule->{'params'}->{'mode'} // '', 'time', 'in time mode');
	is($rule->{'params'}->{'person'} // '', 'jim eastman', 'with the spoken person');
	is($rule->{'params'}->{'period'} // '', 'this year', 'and the period');
	my $jam_rule = eval { &subs::guide_turn_action_rule({ question => 'How much time have I spent with Jam Eastman this year?' }) };
	ok(!$jam_rule || ($jam_rule->{'action'} // '') ne 'recall',
		'the near-miss Jam Eastman does not fast-route to recall');
}

# ---- the shared near-name scorer -------------------------------------------
{
	is(&subs::guide_name_near_score('Sufjan Stevens', 'sufjan stevens'), 1,
		'an exact name scores 1');
	cmp_ok(&subs::guide_name_near_score('Sufjahn Stevens', 'Sufjan Stevens'), '>=', 0.8,
		'an extra letter in a name is still near');
	cmp_ok(&subs::guide_name_near_score('Sufian Steven', 'Sufjan Stevens'), '>=', 0.8,
		'a dropped letter in each word is still near');
	cmp_ok(&subs::guide_name_near_score('sufajn stevens', 'Sufjan Stevens'), '>=', 0.8,
		'an adjacent swap is one slip, not two edits');
	cmp_ok(&subs::guide_name_near_score('podcst', 'Podcast'), '>=', 0.8,
		'a missing letter in one word is near');
	is(&subs::guide_name_near_score('cat', 'hat'), 0, 'a short word is only matched spelled the same');
	is(&subs::guide_name_near_score('Sufjan', 'Sufjan Stevens'), 0,
		'a different word count is not near');
	is(&subs::guide_name_near_score('garden', 'garage'), 0, 'a distant name stays unmatched');
}

done_testing();
