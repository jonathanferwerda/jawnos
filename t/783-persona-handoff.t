# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Loader.pm perl/gb/03_engines_and_tools.pl lib/JawnOS/Domain/Ai.pm scripts/persona_audit.pl lib/JawnOS/Controller/manager_configure4.pm templates/configure/system_setting_list.html.ep
# covers:    The recorded handoff. The `handoff` guide tool is declared from the
#            fallback row and emitted into the jawncode source; it is an
#            `always` voice verb; the domain helper names the human (a person
#            from the roster, the principal, or the person's own words) and
#            returns outcome `handoff`; the executor routes to it and the
#            controller records that outcome; the persona audit counts handoffs
#            and the Sys card shows them.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/Guide.pm";
require "$root/scripts/persona_audit.pl";

# ---------------------------------------------------------------- the declaration

my ($row) = grep { ($_->{'name'} // '') eq 'handoff' } @gb::guide_tools_fallback;
ok($row, 'the fallback carries the handoff tool');
ok(!$row->{'peer'}, 'the handoff is not offered on the peer surface');
like($row->{'desc'}, qr/hand a decision to a human/, 'the tool says what it is for');
like($row->{'desc'}, qr/never guess or sign for someone/, 'the tool keeps the handoff floor');

my @live = grep { ($_->{'name'} // '') eq 'handoff' } @gb::guide_tools;
is(scalar @live, 1, 'the runtime tool catalogue carries one handoff');

my $source = read_file("$root/perl/gb/guide_tools.jawncode");
like($source, qr/\(define-capability \(handoff\)/, 'the jawncode source declares the handoff');

# ---------------------------------------------------------------- the executor

my $part29 = read_file("$root/lib/JawnOS/Manager/Part29.pm");
like($part29, qr/if \(\$name eq 'handoff'\)/, 'the executor routes the handoff');
like($part29, qr/&subs::guide_handoff\(/, 'the executor calls the domain helper');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($controller, qr/\$r->\{'outcome'\}[^\n]*eq 'handoff'/, 'the controller records the handoff outcome');
like($controller, qr/\$terminal = 1 if \$outcome eq 'handoff'/, 'a handoff ends the turn');

# ---------------------------------------------------------------- the helper

{
	no warnings 'redefine';
	local *subs::voice_funnel_self_app = sub { '' };
	local *subs::health_person_app = sub { '' };
	local *subs::unformat_name = sub { my $s = shift; $s =~ s/[^A-Za-z0-9]+/_/g; return lc $s };
	local *subs::format_name = sub { my $s = shift; $s =~ s/_/ /g; return join(' ', map { ucfirst } split ' ', $s) };
	local *subs::ui = sub { return $_[0] };

	my $principal = subs::guide_handoff({ to => 'the principal', reason => 'this needs a doctor' });
	ok($principal->{'ok'}, 'a principal handoff is ok');
	is($principal->{'outcome'}, 'handoff', 'the helper reports the handoff outcome');
	is($principal->{'to'}, 'the principal', 'the principal is named when no person resolves');
	like($principal->{'speech'}, qr/this needs a doctor/, 'the reason reaches the speech');
	like($principal->{'speech'}, qr/Please take it to them/, 'the helper asks the person to hand off');
	unlike($principal->{'speech'}, qr/I (?:am|feel|understand)/i, 'the helper claims no feeling of its own');

	my $named = subs::guide_handoff({ to => 'Dr Chen', reason => 'a medical question' });
	is($named->{'to'}, 'Dr Chen', 'the person\'s own words name the human when no roster person matches');
	like($named->{'speech'}, qr/This one needs Dr Chen/, 'the speech names the human');

	local *subs::health_person_app = sub { return 'jon_ferwerda' };
	local *subs::format_name = sub { return 'Jon Ferwerda' };
	my $roster = subs::guide_handoff({ to => 'jon', reason => '' });
	is($roster->{'to'}, 'Jon Ferwerda', 'a roster person is named in full');
}

# ---------------------------------------------------------------- the voice

is(subs::voice_verb_group('handoff'), 'always', 'the handoff is an always voice verb');
is(subs::voice_verb_allowed({ level => 'answers', types => {} }, 'handoff'), 1,
	'the handoff is allowed at the answers voice level');

# ---------------------------------------------------------------- the audit

my $now = 1_700_000_000_000;
my $report = persona_audit_report(
	[
		{ timestamp => $now, surface => 'guide', outcome => 'handoff' },
		{ timestamp => $now, surface => 'guide', outcome => 'ran' },
	],
	{ since => $now - 86400000, days => 7 },
);
is($report->{'handoffs'}, 1, 'the audit counts a handoff');
is($report->{'turns'}, 2, 'and still counts the turns');

my $sys = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($sys, qr/handoffs => \(\$report->\{'handoffs'\} \|\| 0\)/, 'the Sys run summary carries handoffs');
my $tpl = read_file("$root/templates/configure/system_setting_list.html.ep");
like($tpl, qr/handoffs/, 'the Sys card shows handoffs');

done_testing();
