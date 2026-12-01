# tests-for: lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/plat_setting_list.html.ep public/js/manager/configure/03_platform_misc.js perl/help/topics_functions.pl
# covers:    The Ollama card's two cloud lists: the route and action behind them,
#            the panel markup and the JavaScript that fills both lists, and the
#            guide text that describes them.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_configure4.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
my $template = read_file("$root/templates/configure/plat_setting_list.html.ep");
my $js = read_file("$root/public/js/manager/configure/03_platform_misc.js");
my $help = read_file("$root/perl/help/topics_functions.pl");

# --- the route and its action ------------------------------------------------
like($routes,
	qr/\[\s*19440\s*,\s*'post'\s*,\s*'\/manager\/configure\/ollama_cloud'\s*,\s*'action_19440'\s*\]/,
	'the panel posts to one route, and its action is named for the index');
like($controller, qr/^sub action_19440\b/m, 'the action exists in the configure controller');
like($controller, qr/\$c->session\('privilege'\)\s*\|\|\s*''\)\s*eq\s*'citizen'/,
	'a write carries its own citizen check');
like($controller, qr/ai_ollama_cloud_names\(\s*\[\s*\$model\s*\]\s*\)/,
	'the model name is normalised before it is stored');
like($controller, qr/ai_ollama_cloud_models\(\).*ai_ollama_cloud_set/s,
	'the action toggles the house list through the shared helpers');
like($controller, qr/ai_ollama_cloud_catalogue\(\{\s*refresh\s*=>/,
	'and can force the catalogue to be read again');
like($controller, qr/ai_provider_ready\(\s*'ollama_cloud'\s*\)/,
	'the answer says whether the key is ready');

# --- the panel ---------------------------------------------------------------
like($template, qr/id="ollama_cloud_available"/, 'the available list has a place to land');
like($template, qr/id="ollama_cloud_installed"/, 'and so does the house list');
like($template, qr/id="ollama_cloud_filter"/, 'with a filter over the available models');
like($template, qr/id="ollama_cloud_refresh"/, 'and a refresh button');
like($template, qr/\(\$p->\{'id'\}\s*\|\|\s*''\)\s*eq\s*'ollama'/,
	'the block is drawn only inside the Ollama card');
like($template, qr/&subs::ui\('Ollama cloud models'\)/, 'its heading is translatable');
like($template, qr/&subs::ui\('Available from Ollama'\)/, 'the available list is named in the panel');
like($template, qr/&subs::ui\('Installed for the house'\)/, 'and the installed list is too');

# --- the JavaScript ----------------------------------------------------------
like($js, qr/url:\s*'\/manager\/configure\/ollama_cloud'/, 'the panel calls the route');
like($js, qr/function ollamaCloudLoad/, 'a loader fetches the state');
like($js, qr/function ollamaCloudRender/, 'a renderer paints both lists');
like($js, qr/function ollamaCloudFilter/, 'the filter narrows the available list');
like($js, qr/\.on\('click',\s*'\.ollama_cloud_toggle'/, 'a row button adds or removes a model');
like($js, qr/\.on\('click',\s*'#ollama_cloud_refresh'/, 'the refresh button re-reads the catalogue');
like($js, qr/ollamaCloudLoad\(\);/, 'loading the Plat panel also loads the lists');
like($js, qr/data:\s*\{\s*model:\s*model,\s*on:\s*on\s*\?\s*1\s*:\s*0/,
	'a toggle sends the model and whether it is being added');

# --- the guide ---------------------------------------------------------------
like($help, qr/Available from Ollama/, 'the guide names the available list');
like($help, qr/Installed for the house/, 'and the house list');
like($help, qr/do not need Ollama on the device/, 'and says no local Ollama is needed');

done_testing();
