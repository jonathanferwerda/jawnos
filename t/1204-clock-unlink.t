# tests-for: public/js/manager/clock.js templates/apps/clock/body.html.ep templates/apps/clock/style.html.ep perl/help/topics_apps.pl lib/JawnOS/Controller/manager_clock.pm
# covers:    An alarm's linked appointment can be taken off. The picker only
#            adds a link, so without a clear control re-pressing the selected
#            app commits it again and the link appears to come back. Both the
#            first paint and the live render carry a cross beside the field;
#            it empties data-app (not just the text) and saves through the
#            same change event as every other alarm field.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root    = repo_root();
my $js      = read_file("$root/public/js/manager/clock.js");
my $body    = read_file("$root/templates/apps/clock/body.html.ep");
my $style   = read_file("$root/templates/apps/clock/style.html.ep");
my $route   = read_file("$root/lib/JawnOS/Controller/manager_clock.pm");
my $help    = read_file("$root/perl/help/topics_apps.pl");

# --- the first paint has a clear cross beside the picker ---------------------
like($body,
	qr/<div class="clock_app_picker">[\s\S]*?class="clock_app_clear"[\s\S]*?<\/div>/,
	'the server-rendered picker carries a clear cross');
like($body,
	qr/class="clock_app_clear".*?hint="<%= &subs::ui\('Clear the linked appointment'\) %>"/,
	'and it is a named control for help and the Guide');
like($body,
	qr/class="clock_app_clear".*?\$alarm->\{'app'\} \? '' : ' style="display:none;"'/,
	'the cross is shown only when the alarm has a linked app');

# --- the live render has the same cross -------------------------------------
like($js,
	qr/html \+= '<button type="button" class="clock_app_clear"/,
	'the alarm redraw carries the clear cross too');
like($js,
	qr/jawnosT\('Clear the linked appointment'\)/,
	'named in the live render as well');
like($js,
	qr/\(alarm\.app \? '' : ' style="display:none;"'\)/,
	'and it follows the linked app in the redraw');

# --- the cross clears the link, not only the text ----------------------------
like($js,
	qr/\$\(document\)\.on\('click', '\.clock_app_clear'[\s\S]*?input\.attr\('data-app', ''\)[^;]*\.val\(''\)[\s\S]*?input\.trigger\('change'\)/,
	'the cross empties data-app and saves through change');
like($js,
	qr/\$\(this\)\.siblings\('\.clock_app_clear'\)\.toggle/,
	'the cross follows the text as it is typed or cleared');
like($js,
	qr/input\.siblings\('\.clock_app_clear'\)\.toggle\(app != ''\)/,
	'and it appears when a picker row links an app');

# --- the clear reaches the server as an empty app ----------------------------
like($js,
	qr/app: app_input\.attr\('data-app'\) \|\| app_input\.val\(\) \|\| ''/,
	'the save sends app from data-app, so the cross clears even when the label remains');
like($route,
	qr/\$alarm->\{'app'\} = length \$app \? &subs::unformat_name\(\$app\) : '';/,
	'an empty app parameter clears the alarm link on the server');

# --- a cross the person can see ---------------------------------------------
like($style, qr/\.clock_app_clear\s*\{/, 'the cross has its own style');
like($help,
	qr/the cross beside the field clears the link/,
	'and the Clock help says where the cross is');

done_testing();
