# tests-for: lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm templates/apps/office_app.html.ep public/js/manager/office/05_events.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office asset GC from the window: a dry-run default, removal only
#            with apply=1 and confirm=1, the Files panel's Clean unused images
#            control arming a second press, and the route/help/roadmap wiring.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $routes = slurp('lib/JawnOS/Routes/manager_office.pm');
like($routes, qr/\[99989, 'post', '\/manager\/office_app\/asset_gc', 'action_99989'\]/,
	'the asset GC route is registered');
my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/sub action_99989\b/, 'and the controller defines it');
like($controller, qr/confirm=1 is required to remove unused images/,
	'an apply without confirm=1 is refused');
like($controller, qr/office_asset_gc\(\{[\s\S]*apply\s*=>\s*\$apply/,
	'and the action calls the store rule with the apply flag');

my $template = slurp('templates/apps/office_app.html.ep');
like($template, qr/id="office_asset_gc"[^>]*hint="[^"]*Remove embedded images/,
	'the Files panel carries Clean unused images');
my $js = slurp('public/js/manager/office/05_events.js');
like($js, qr/\$\(document\)\.on\('click', '#office_asset_gc'/, 'the control has its own press');
like($js, qr/url: '\/manager\/office_app\/asset_gc'/, 'and posts to the asset GC route');
like($js, qr/apply: 1, confirm: 1/, 'the second press sends apply=1 and confirm=1');
like($js, qr/Press again to remove them\./, 'and asks for the second press');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Clean unused images'/, 'the help topic names the control');
like($help, qr/removes them on a second press within ten seconds/,
	'and explains the two-press rule');
like(slurp('docs/office-roadmap.md'), qr/POST \/manager\/office_app\/asset_gc/,
	'the roadmap records the route');

done_testing();
