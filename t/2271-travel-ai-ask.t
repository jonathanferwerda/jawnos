# tests-for: lib/JawnOS/Domain/TravelAi.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Routes/manager_travel.pm templates/travel/travel.html.ep public/js/manager/travel.js public/js/manager/travel/10_ai_panel.js perl/help/topics_people.pl templates/configure/plat_setting_list.html.ep
# covers:    The Travel AI panel asks about the ground a Travel window is showing:
#            the context block names the view's places/maps/look counts and never
#            a coordinate; a missing role answers a plain error, not an invented
#            answer; the route row, controller actions, panel template and JS part
#            exist and the travel topic names the panel.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
subs::preload('travel_ai_question travel_ai_trim travel_ai_ask travel_ai_system_prompt travel_ai_context ai_role_models ai_chat_role ai_role_thinking_effective');

# --------------------------------------------------------------- the question
is(subs::travel_ai_question("  what roads are here \n"), 'what roads are here', 'a question is trimmed and folded');
is(subs::travel_ai_question(''), '', 'an empty question is refused');
ok(length(subs::travel_ai_question('x' x 5000)) <= 1000, 'a huge question is bounded');
is(subs::travel_ai_question(undef), '', 'no question is empty');

is(subs::travel_ai_trim("  hello\n\n\n\nworld \n"), "hello\n\nworld", 'an answer is trimmed and its blank runs fold');
ok(length(subs::travel_ai_trim('y' x 9000)) <= 4000, 'a huge answer is bounded');

# --------------------------------------------------------------- the context
my $facts = {
	zoom => 15, provider => 'osm', click => 'Waterloo',
	maps => [ { name => 'home_map.png', guessed => 0 }, { name => 'guess: north.png', guessed => 1 } ],
	places => [ { name => 'Home', app => 'home' }, { name => 'Work', app => 'work' } ],
	look => { placed => 1, fixes => 12, visits => 2, name => '' },
};
my $ctx = subs::travel_ai_context($facts);
like($ctx, qr/^VIEW: the ground around Home, Work \(zoom 15, provider osm\)/m, 'the view names the places in it');
like($ctx, qr/A place name the map service gives for it: Waterloo/, 'the reverse-geocoded place name rides along');
like($ctx, qr/MEASURED MAPS IN VIEW: home_map\.png; a guessed map guess: north\.png/, 'measured maps are named, guesses marked');
like($ctx, qr/PLACES IN VIEW \(measured home plates\): Home, Work/, 'the measured places are named');
like($ctx, qr/SAVED LOOK: saved over measured ground, fixes in the ground 12, visits the fixes belong to 2/, 'the look counts are carried');
like($ctx, qr/USUAL PATHS: not derived yet/, 'an underived slice says so instead of inventing');
like($ctx, qr/ONE-TIME SPOTS: not derived yet/, 'a one-time-spots summary says it is not derived yet');
like($ctx, qr/do not invent street or water names/, 'the road/water rule is in the context');
unlike($ctx, qr/-?\d{2,3}\.\d{3,}/, 'no raw coordinate leaks into the context text');

my $empty = subs::travel_ai_context({ zoom => 12, maps => [], places => [], look => undef });
like($empty, qr/MEASURED MAPS IN VIEW: none/, 'a view with no measured maps says none');
like($empty, qr/SAVED LOOK: none saved for this exact cell yet/, 'no look is said, not guessed');
like($empty, qr/^VIEW: the map on screen \(zoom 12, provider none\)/m, 'an unnamed view reads plainly');

my $sys = subs::travel_ai_system_prompt($ctx);
like($sys, qr/CONTEXT:\n/, 'the system prompt carries the context block');
like($sys, qr/does not invent a specific street, water body, or property name/, 'the prompt forbids invented names');
like($sys, qr/say plainly that the house has not named it/, 'the prompt tells the model to admit a gap');

# --------------------------------------------------------------- ask: no role
my (@calls);
local *subs::ai_role_thinking_effective = sub { return '' };
local *subs::ai_role_models = sub { return ('', '') };
local *subs::ai_chat_role = sub { push @calls, [ @_ ]; return ('an answer', undef) };
my $res = subs::travel_ai_ask($facts, 'what is here?');
is($res->{'error'}, 'no Travel model is set', 'a house with no role says so plainly');
is($res->{'answer'}, '', 'and invents no answer');
is(scalar @calls, 0, 'no model is called when no role is set');

# --------------------------------------------------------------- ask: Travel role answers
local *subs::ai_role_models = sub { return ('model-x', '') };
local *subs::ai_chat_role = sub {
	push @calls, [ @_ ];
	return ('There is a park here.', undef);
};
$res = subs::travel_ai_ask($facts, 'what is this park?');
ok($res->{'error'} ? 0 : 1, 'a set role answers');
is($res->{'answer'}, 'There is a park here.', 'the model answer is returned');
is($res->{'role'}, 'travel_assistant', 'the dedicated Travel role is asked');
is($res->{'context_used'}{'role'}, 'travel_assistant', 'the answer names the role');
is($res->{'context_used'}{'places'}, 2, 'the facts carry the place count');
is($res->{'context_used'}{'look'}, 1, 'and whether a look was used');
my $last = $calls[-1];
my ($asked_role, $asked_msgs) = @{ $last };
is($asked_role, 'travel_assistant', 'the role call names the role');
like($asked_msgs->[0]{'content'}, qr/CONTEXT:/, 'the system message carries the context');

# --------------------------------------------------------------- ask: fallback to the Guide
local *subs::ai_role_models = sub { return ($_[0] eq 'travel_assistant' ? ('', '') : ('guide-model', '')) };
$res = subs::travel_ai_ask($facts, 'what is here?');
is($res->{'role'}, 'help_assistant', 'an unset Travel role falls back to the Guide model');
is($res->{'answer'}, 'There is a park here.', 'and the Guide model answers');

# --------------------------------------------------------------- ask: empty question
$res = subs::travel_ai_ask($facts, '   ');
is($res->{'error'}, 'ask a question about the map first', 'an empty ask is refused before any model call');

# ------------------------------------------------------------- the route row
my $routes = read_file("$root/lib/JawnOS/Routes/manager_travel.pm");
my @ask = $routes =~ /\[\s*(\d+)\s*,\s*'post'\s*,\s*'\/manager\/travel\/ask'\s*,\s*'(action_\d+)'\s*\]/;
is(scalar @ask, 2, 'the ask POST route is registered') or diag("rows: " . scalar @ask);
is($ask[1], "action_$ask[0]", 'the ask row names the action for its own index');
isnt($ask[0], 99000, 'the ask row has its own route index (not the look POST)');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");
like($controller, qr/^\s*sub\s+\Q$ask[1]\E\b/m, 'the ask action exists in the controller');
like($controller, qr/sub\s+travel_ai_facts/, 'the view facts are gathered by a helper');
like($controller, qr/\$c->param\('question'\)/, 'the action reads the question');
like($controller, qr/render_in_subprocess/, 'the model call runs off the request worker');
like($controller, qr/travel_ai_ask/, 'the action asks the Travel domain');
like($controller, qr/travel_ai_view_has/, 'the helper tests places in the view');

# --------------------------------------------------------------- the panel template
my $tpl = read_file("$root/templates/travel/travel.html.ep");
like($tpl, qr/id="travel_ai_toggle"/, 'the toolbar carries a Travel AI button');
like($tpl, qr/id="travel_ai_close"/, 'the panel has a close button');
like($tpl, qr/id="travel_ai_ask"/, 'the panel has a question input');
like($tpl, qr/id="travel_ai_send"/, 'and a send button');
like($tpl, qr/id="travel_ai_log"/, 'and a conversation log');

# --------------------------------------------------------------- the client part
my $panel_js = read_file("$root/public/js/manager/travel/10_ai_panel.js");
like($panel_js, qr/function travelAiOpen\(win\)/, 'the panel opens');
like($panel_js, qr/function travelAiSend\(win\)/, 'the panel sends');
like($panel_js, qr{manager/travel/ask}, 'by posting to the ask route');
like($panel_js, qr/nw_lat: b\.nw\.lat/, 'the view bounds ride along');
like($panel_js, qr/question: q/, 'the question rides along');
my $travel_js = read_file("$root/public/js/manager/travel.js");
like($travel_js, qr/10_ai_panel\.js/, 'the travel index manifest names the AI panel part');
like($travel_js, qr/view: 'ai'/, 'the long-press menu carries the ask entry');
like($travel_js, qr/travelAiOpen\(w\)/, 'and opens the panel through it');

# --------------------------------------------------------------- the help topic
my $topic = read_file("$root/perl/help/topics_people.pl");
like($topic, qr/Travel AI button/, 'the travel topic names the Travel AI button');
like($topic, qr/Only names and counts reach the model/, 'and the privacy rule');
like($topic, qr/10_ai_panel\.js/, 'and lists the panel template part');

# --------------------------------------------------------------- the role row
my $plat = read_file("$root/templates/configure/plat_setting_list.html.ep");
like($plat, qr/\[\s*'travel_assistant',\s*'Travel \(map questions\)'/, 'Configure Plat offers the Travel role');

# --------------------------------------------------------------- the loader map
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/travel_ai_ask/, 'the Travel AI subs are registered in the domain loader');

done_testing();
