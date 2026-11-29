# tests-for: templates/apps/health.html.ep
# covers:    The Health page renders. t/297 compiles every template but never
#            runs one, so the first version called encode_json without importing
#            it and the route 500ed at render time. Executing the unlocked
#            branch catches a missing import or a bare variable.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Template;
use JawnOSTest;

my $root = JawnOSTest::root();
my $src = read_file("$root/templates/apps/health.html.ep");

# Bare Mojo::Template has no app helpers, so the padlock include is stubbed;
# the whole template must still compile, and the unlocked branch runs.
my $html = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1, prepend => "sub include { return '' }\n")->render($src, {
		locked => 0,
		unlock => '',
		now => 1764000000000,
		private_open => 0,
		appointments => [],
		appointment_zones => {},
		clothing => [],
		profile => { sex => 'neutral', age => 40, height_cm => 175, weight_kg => 75 },
		experiences => [ { zone => 'head', kind => 'headache', severity => 0.6, ts => 1764000000000 } ],
	});
};
is($@, '', 'the health template renders without dying') or diag($@);
like($html // '', qr/id="health"/, 'the app root is drawn');
like($html // '', qr/data-pill="now"/, 'the Now pill is drawn');
like($html // '', qr/data-pill="history"/, 'the History pill is drawn');
like($html // '', qr/data-pill="designate"/, 'the Designate pill is drawn');
like($html // '', qr/"headache"/, 'the experience record reaches the page');
like($html // '', qr/data-pill="appointments"/, 'the Appointments pill is drawn');
like($html // '', qr/id="health_appointments"/, 'the Appointments panel is drawn');
like($html // '', qr/id="health_appointment_zones"/, 'the placement map reaches the page');
like($html // '', qr/id="health_clothing"/, 'the clothing list reaches the page');
like($html // '', qr/id="health_clothing_chips"/, 'the Designate panel holds the clothing chips');
like($html // '', qr/id="health_assign_hint"/, 'the panel says how to place an appointment');
like($html // '', qr/id="health_profile_save"/, 'the body profile form is drawn');
like($html // '', qr/id="health_profile_age"[^>]*value="40"/, 'age starts at the profile value');
like($html // '', qr/id="health_profile_height"[^>]*value="175"/, 'height starts at the profile value');
like($html // '', qr/id="health_profile_weight"[^>]*value="75"/, 'weight starts at the profile value');

like($html // '', qr/data-view="front"/, 'the Front view is offered');
like($html // '', qr/data-view="back"/, 'the Back view is offered');
like($html // '', qr/id="health_zone_hint"/, 'the part under the pointer is named');

# A private note is free text and lands in a <script> tag; a closing tag in it
# must not break out. The controller escapes '<' before the page sees the JSON.
my $evil = eval {
	Mojo::Template->new(vars => 1, auto_escape => 1, prepend => "sub include { return '' }\n")->render($src, {
		locked => 0, unlock => '', now => 1764000000000,
		private_open => 1,
		appointments => [ { uuid => 'u1', app => 'private', title => '</script><b>x</b>', timestamp => 1764000000000, notes => '<img>', private => 1 } ],
		appointment_zones => {},
		clothing => [],
		profile => { sex => 'neutral', age => 40, height_cm => 175, weight_kg => 75 },
		experiences => [],
	});
};
unlike($evil // '', qr{</script><b>x</b>}, 'an appointment note cannot close the JSON script tag');
ok(index($evil // '', '\\u003c') >= 0, 'the angle bracket is escaped instead');

done_testing();
