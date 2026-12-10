# tests-for: templates/manager.html.ep templates/apps/clock/nav.html.ep perl/help/topics_apps.pl
# covers:    The taskbar clock's little menu is its own fragment, so the Clock
#            help topic can list the menu as a source without going stale on
#            every manager-shell edit. The shell includes it once; the labels
#            stay translated and the five faces still point at their actions.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root  = repo_root();
my $shell = read_file("$root/templates/manager.html.ep");
my $nav   = read_file("$root/templates/apps/clock/nav.html.ep");
my $help  = read_file("$root/perl/help/topics_apps.pl");

like($shell, qr/<%= include 'apps\/clock\/nav' %>/, 'the shell includes the clock menu fragment');
unlike($shell, qr/id="clock_nav"/, 'and no longer keeps the menu itself');
ok(length $nav, 'the fragment exists');
like($nav, qr/<div id="clock_nav" class="clock_nav" role="menu"/, 'it is the clock menu');
like($nav, qr/data-clock-open="alarm"/, 'with the alarm face');
like($nav, qr/data-clock-open="stopwatch"/, 'the stopwatch face');
like($nav, qr/data-clock-open="timer"/, 'the timer face');
like($nav, qr/data-clock-open="world"/, 'the world clock face');
like($nav, qr/data-clock-action="time_machine"/, 'and the time machine');
like($nav, qr/&subs::lang\('clock'\)/, 'the menu label is translated');

like($help, qr/templates => \[[^\]]*'templates\/apps\/clock\/nav\.html\.ep'/, 'the Clock topic lists the fragment');
my ($clock_line) = grep { /'templates\/apps\/clock\.html\.ep'/ } split /\n/, $help;
ok($clock_line && $clock_line !~ /templates\/manager\.html\.ep/, 'and no longer the manager shell');

done_testing();
