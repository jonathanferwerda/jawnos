# tests-for: lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Domain/File.pm public/js/chunks/console_router.js desktop/jawnos_desktop/widget.py desktop/tests/test_companion.py
# covers:    The native Guide panels share the WebUI's multi-step action loop and
#            delegate browser-only page actions to the open WebUI page through
#            POST /manager/help/page_action, pageAgentRun and the shared
#            page_result cache; the GTK panel runs six steps with the repeat
#            guard and falls back to /manager/help/verb.

use strict;
use warnings;
use utf8;
use Test::More;
use File::Slurp qw(read_file);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource qw(repo_root);

my $root = repo_root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_help.pm");
my $ctrl   = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my $file   = read_file("$root/lib/JawnOS/Domain/File.pm");
my $router = read_file("$root/public/js/chunks/console_router.js");
my $widget = read_file("$root/desktop/jawnos_desktop/widget.py");

like($routes, qr{'post',\s*'/manager/help/page_action',\s*'action_37766'}, 'the page action route is registered');
like($routes, qr{'post',\s*'/manager/help/page_result',\s*'action_37767'}, 'the page result POST route is registered');
like($routes, qr{'get',\s*'/manager/help/page_result',\s*'action_37768'}, 'the page result GET route is registered');

like($ctrl, qr/sub action_37766 \{[\s\S]*?jawnos_request_id[\s\S]*?pageAgentRun/s,
	'the page action route tags the command and sends it to the page');
like($ctrl, qr/sub action_37767 \{[\s\S]*?cache_set[\s\S]*?guide_page_result/s,
	'the result POST stores under the shared page-result cache');
like($ctrl, qr/sub action_37768 \{[\s\S]*?cache_get[\s\S]*?guide_page_result/s,
	'the result GET polls the shared page-result cache');
like($file, qr/guide_page_result/, 'the page-result cache context is shared across workers');

like($router, qr/jawnos_request_id/, 'the page console command recognises a native panel request');
like($router, qr{helpDoAction\(spec, finish, '', null\)}, 'the page runs the full Guide action helper');
like($router, qr{/manager/help/page_result}, 'and posts the result back to the manager');
like($router, qr{pageAgentDo\(spec, finish, null\)}, 'a page-only action falls back to the page agent');

like($widget, qr/for step in range\(6\)/, 'the GTK panel runs the six-step action loop');
like($widget, qr/panel_action_sig\(action\)/, 'the GTK panel skips a repeated action');
like($widget, qr{/manager/help/page_action}, 'the GTK panel delegates browser actions to the page bridge');
like($widget, qr{/manager/help/page_result\?id=}, 'and polls the page result');
like($widget, qr{/manager/help/verb}, 'with a server verb fallback');

done_testing();
