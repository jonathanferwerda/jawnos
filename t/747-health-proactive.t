# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_misc6.pm lib/JawnOS/Domain/HealthInitiative.pm
# covers:    The two proactive Health surfaces. The voice speaks first on a
#            greeting-only turn (never on a command), behind the house padlock,
#            with the Handbook's Today hint. The clothesline rail prepends one
#            "Rest?" pill for a single response when the house is open and the
#            hint exists - never writing it into the shared house cache.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::Ai;

my $root = JawnOSTest::root();

# --- the voice's greeting rule: a greeting only, never a command -------------

ok(subs::_voice_health_greeting('good morning'), 'a good morning is a greeting');
ok(subs::_voice_health_greeting('Hi.'), 'a bare hi, punctuation and all, is a greeting');
ok(subs::_voice_health_greeting('hey jawn'), 'the wake words alone are a greeting');
ok(subs::_voice_health_greeting('good evening'), 'a good evening is a greeting');
ok(!subs::_voice_health_greeting('play music'), 'a command is not a greeting');
ok(!subs::_voice_health_greeting('hi, play music'), 'a greeting with a command after it is a command');
ok(!subs::_voice_health_greeting('remind me at noon'), 'a reminder is not a greeting');
ok(!subs::_voice_health_greeting(''), 'an empty turn is not a greeting');
ok(!subs::_voice_health_greeting(undef), 'no text is not a greeting');

# --- the voice brain wires the greeting to the hint -------------------------

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
my ($voice_body) = $ai =~ /(sub _voice_brain_turn \{.*?)(?=^sub |\z)/ms;
ok(defined $voice_body && length $voice_body, 'the voice brain body is present');
my ($greeting_block) = ($voice_body // '') =~ /(if \(&subs::_voice_health_greeting\(\$text\).*?)\n\t\$meta->\{'voice_model'\}/s;
ok(defined $greeting_block && length $greeting_block, 'the greeting block sits after the health-interest block');
like($greeting_block // '', qr/_voice_health_greeting\(\$text\)/, 'the voice brain checks the greeting rule');
like($greeting_block // '', qr/padlock_global_locked/, 'the voice brain checks the house padlock');
like($greeting_block // '', qr/health_initiative_hint\(\{/, 'the voice brain asks for the initiative hint');

# --- the rail helper: one pill, only when the door is open and a hint exists -

require "$root/lib/JawnOS/Controller/manager_misc6.pm";
# The real settings reader exists before the stub replaces it, so the test never
# sees a redefine warning when some other helper loads Name.pm mid-call.
require JawnOS::Domain::Name;

my $hint_state   = { ok => 1, app => 'health', day => '2026-12-08', text => 'You have sounded flat today - want to log it?' };
my $locked_state = 0;
{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::health_initiative_hint = sub { return $hint_state };
	local *Manager::padlock_global_locked = sub { return $locked_state };
	local *subs::settings_grabber = sub { return { colour => 'green', dark_colour => 'darkgreen' } };

	my $line = [ { app => 'notes', name => 'notes', formatted_name => 'Notes' } ];

	my $out = Manager::_clothesline_health_line(undef, $line);
	is(ref $out, 'ARRAY', 'an open house with a hint returns a rail array');
	is(scalar @{$out}, 2, 'the pill is prepended, the stored line kept');
	is($out->[0]{'app'}, 'health', 'the pill opens Health');
	is($out->[0]{'name'}, 'health', 'the pill names the Health appointment');
	ok(defined $out->[0]{'formatted_name'} && length $out->[0]{'formatted_name'}, 'the pill has its formatted name');
	is($out->[0]{'health_hint'}, 1, 'the pill is marked a health hint');
	is($out->[0]{'head'}, 1, 'the pill leads the head');
	is($out->[0]{'title'}, $hint_state->{'text'}, 'the pill carries the hint as its title');
	is($out->[1]{'app'}, 'notes', 'the stored line follows the pill');

	$locked_state = 1;
	my $locked = Manager::_clothesline_health_line(undef, $line);
	is_deeply($locked, $line, 'a locked house leaves the rail untouched');
	$locked_state = 0;

	$hint_state = {};
	my $none = Manager::_clothesline_health_line(undef, $line);
	is_deeply($none, $line, 'no hint leaves the rail untouched');
	$hint_state = { ok => 1, text => 'x', app => 'health' };
}

# The helper may only build the reply; the shared house cache is a write it
# must never make.
my $controller = read_file("$root/lib/JawnOS/Controller/manager_misc6.pm");
my ($helper_body) = $controller =~ /(sub _clothesline_health_line \{.*?)(?=^sub |\z)/ms;
ok(defined $helper_body && length $helper_body, 'the rail helper is defined');
unlike($helper_body // '', qr/setting_setter/, 'the helper writes no setting');
unlike($helper_body // '', qr/clothesline_house_setting/, 'the helper never touches the shared clothesline cache');

# --- both rail routes use the helper ----------------------------------------

my ($viewer_body) = $controller =~ /(sub action_25183 \{.*?)(?=^sub |\z)/ms;
ok(defined $viewer_body && length $viewer_body, 'the appointment_viewer action is present');
like($viewer_body // '', qr/_clothesline_health_line\(\$c,\s*\$clothesline\)/,
	'appointment_viewer prepends the Health pill to its own response');

my ($rail_body) = $controller =~ /(sub action_25345 \{.*?)(?=^sub |\z)/ms;
ok(defined $rail_body && length $rail_body, 'the clothesline_rail action is present');
like($rail_body // '', qr/_clothesline_health_line\(\$c,\s*\$clothesline\)/,
	'clothesline_rail prepends the Health pill to its own response');

# --- the loader maps the new greeting helper --------------------------------

ok(subs::provides('_voice_health_greeting'), 'the greeting helper is mapped in the domain loader');

done_testing();
