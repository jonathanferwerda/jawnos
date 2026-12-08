# tests-for: lib/JawnOS/Domain/HealthInitiative.pm lib/JawnOS/Manager/Part27.pm lib/JawnOS/Controller/manager_misc10.pm templates/handbook/today.html.ep public/css/manager.css perl/help/topics_apps.pl perl/help/topics_configure.pl
# covers:    The unprompted Health hint on the Handbook's Today page. The
#            derivation is injected through the `derived` seam, so this test
#            reads no database.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::HealthInitiative;

my $root = JawnOSTest::root();
my $day  = '2026-12-08';

# The same fact the Health window shows: a demanding day with no rest logged.
my $derived_today = {
	ok           => 1,
	suggest_rest => [ [ 'suggest_rest', 'jon', $day ] ],
	recur        => [],
};

# --- the door: no allowance means no hint -------------------------------------

is_deeply(subs::health_initiative_hint({ day => $day, derived => $derived_today }), {},
	'no allow -> no hint');
is_deeply(subs::health_initiative_hint({ allow => 0, day => $day, derived => $derived_today }), {},
	'allow false -> no hint');

# --- the hint for a day the derivation suggests rest on ----------------------

my $hint = subs::health_initiative_hint({ allow => 1, day => $day, derived => $derived_today });
is(ref $hint, 'HASH', 'an allowed suggestion returns a hint');
is($hint->{ok}, 1, 'the hint is marked ok');
is($hint->{app}, 'health', 'the hint opens Health');
is($hint->{day}, $day, 'the hint carries the day it belongs to');
like($hint->{text}, qr/want to log/, 'the hint asks the person to log how they feel');
like($hint->{text}, qr/flat/, 'the hint says what the voice sounded like');

# --- a suggestion for another day, or none at all, stays quiet ---------------

is_deeply(subs::health_initiative_hint({
	allow   => 1,
	day     => $day,
	derived => { ok => 1, suggest_rest => [ [ 'suggest_rest', 'jon', '2026-12-07' ] ] },
}), {}, 'a suggestion for another day -> no hint');

is_deeply(subs::health_initiative_hint({
	allow   => 1,
	day     => $day,
	derived => { ok => 1, suggest_rest => [] },
}), {}, 'no suggestion -> no hint');

# A supplied derivation is used as-is, with no re-derive and no database read.
my $injected = subs::health_initiative_hint({
	allow   => 1,
	day     => '2999-01-01',
	derived => { ok => 1, suggest_rest => [ [ 'suggest_rest', 'jon', '2999-01-01' ] ] },
});
is($injected->{day}, '2999-01-01', 'the injected derivation is trusted');

# --- the memo: repeated unlocked renders do not re-derive within a minute -----
# A unique day keeps the package memo clear of the injected cases above; those
# bypass it entirely.

my $memo_day = '2031-05-04';
my $memo_now = 1_800_000_000_000;
{
	my $calls = 0;
	no warnings 'redefine', 'once';
	local *subs::health_logic_derive = sub {
		$calls++;
		return {
			ok           => 1,
			suggest_rest => [ [ 'suggest_rest', 'jon', $memo_day ] ],
			recur        => [],
		};
	};

	my $first  = subs::health_initiative_hint({ allow => 1, day => $memo_day, now => $memo_now });
	my $second = subs::health_initiative_hint({ allow => 1, day => $memo_day, now => $memo_now + 1_000 });
	is($calls, 1, 'the derivation runs once inside the memo window');
	is($first->{ok}, 1, 'the first call returns the hint');
	is($second->{day}, $memo_day, 'the second call returns the memoized hint');
	is($second->{text}, $first->{text}, 'the memoized hint carries the same text');

	my $third = subs::health_initiative_hint({ allow => 1, day => $memo_day, now => $memo_now + 61_000 });
	is($calls, 2, 'the derivation runs again once the memo window has passed');
	is($third->{ok}, 1, 'the refreshed call still returns the hint');
}

# --- the wiring and its gates, from the source -------------------------------

my $part = read_file("$root/lib/JawnOS/Manager/Part27.pm");
my ($today_body) = $part =~ /(sub handbook_today \{.*?)(?=^sub |\z)/ms;
ok(defined $today_body && length $today_body, 'the handbook_today body is present');
like($today_body // '', qr/health_initiative_hint\(\{/, 'handbook_today asks for the initiative hint');
like($today_body // '', qr/health_hint\s*=>\s*\$health_hint/, 'handbook_today returns health_hint');
like($today_body // '', qr/\$is_today\s*&&\s*\$opts->\{'health_allow'\}/,
	'the hint is drawn for today only, and only when allowed');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc10.pm");
my ($action) = $controller =~ /(sub action_34484 \{.*?)(?=^sub |\z)/ms;
ok(defined $action && length $action, 'the Handbook Today action is present');
like($action // '', qr/health_allow\s*=>/, 'the Today route passes the hint allowance');
like($action // '', qr/health_allow\s*=>\s*\(eval\s*\{[^}]*padlock_global_locked\(\$c\)[^}]*\}\s*\?\s*0\s*:\s*1\)/,
	'the house padlock is the door: locked passes 0, open passes 1');

my $template = read_file("$root/templates/handbook/today.html.ep");
like($template, qr/handbook_today_health_hint/, 'the hint has its own class');
ok(index($template, qq{app="<%= \$t->{'health_hint'}{'app'} || 'health' %>"}) >= 0,
	'the hint opens Health');
ok(index($template, qq{\$t->{'health_hint'}{'text'}}) >= 0, 'the template renders the hint text');
like($template, qr/handbook_today_open_app/, 'the hint is a click-through');

my $css = read_file("$root/public/css/manager.css");
like($css, qr/\.handbook_today_health_hint\s*\{[^}]*border-left: 2px solid #7a5/s,
	'the hint reads as a gentle note, not a prediction');

# --- the help topic tells the truth ------------------------------------------

my $handbook_help = read_file("$root/perl/help/topics_configure.pl");
like($handbook_help, qr/voice energy is low and a demanding day has no rest logged/,
	'the Handbook topic names when the hint appears');
like($handbook_help, qr/Health hint above the day/, 'the Handbook topic names the hint');

my $health_help = read_file("$root/perl/help/topics_apps.pl");
like($health_help, qr/Today page also carries a short Health hint/,
	'the Health topic names the Handbook hint');

# --- the loader maps the one new name ----------------------------------------

ok(subs::provides('health_initiative_hint'), 'the initiative hint is mapped in the domain loader');

done_testing();
