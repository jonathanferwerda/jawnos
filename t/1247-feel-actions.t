# tests-for: lib/JawnOS/Domain/HealthLinks.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Part23.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep public/js/manager/health.js public/js/manager/relational.js templates/relational/workspace.html.ep perl/help/topics_apps.pl perl/help/topics_people.pl docs/affect-roadmap.md
# covers:    The Relational board's feeling-to-action links are read back for
#            the Guide, the voice and the Health window: both directions, the
#            map the page names beside a recent feeling, the read-only
#            feel_actions tool, and the padlock on the screen and spoken paths.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json decode_json);
use JawnOSTest;

my $root = root();
local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	db_query db_insert db_update db_select setting_grabber setting_setter
	rightNow device_setter update_database format_name unformat_name
);
require "$root/perl/gb/02_labels_and_collectives.pl";
require "$root/lib/JawnOS/Domain/Guide.pm";
require "$root/lib/JawnOS/Domain/HealthLinks.pm";

local $subs::device = 'health-links-test';
my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { $NOW };
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'health-links-test' });
subs::update_database({});

my $insert = sub {
	my ($app, $setting, $value, $row_uuid) = @_;
	subs::db_insert('settings', {
		app => $app, setting => $setting, value => $value,
		device => 'health-links-test', server_time => "$NOW", timestamp => "$NOW",
		uuid => $row_uuid,
	});
};
$insert->('links_test_feel', 'pos', 'feel', 'row-f-pos');
$insert->('links_test_feel', 'uuid', 'feel-uuid', 'row-f-uuid');
$insert->('links_test_feel', 'sc_action', encode_json(['action-uuid']), 'row-f-sc-action');
$insert->('links_test_walk', 'pos', 'action', 'row-a-pos');
$insert->('links_test_walk', 'uuid', 'action-uuid', 'row-a-uuid');
$insert->('links_test_walk', 'sc_feel', encode_json(['feel-uuid']), 'row-a-sc-feel');
$insert->('links_test_idea', 'pos', 'idea', 'row-i-pos');
$insert->('links_test_idea', 'uuid', 'idea-uuid', 'row-i-uuid');

# ------------------------------------------------------------- the two reads
my $actions = subs::health_feeling_actions('links test feel');
is_deeply([ map { $_->{'app'} } @{$actions} ], ['links_test_walk'], 'a feeling reads its linked action');
is($actions->[0]{'name'}, 'Links Test Walk', 'with a readable name');

my $feelings = subs::health_action_feelings('links test walk');
is_deeply([ map { $_->{'app'} } @{$feelings} ], ['links_test_feel'], 'the action reads its linked feeling');

is_deeply(subs::health_feeling_actions('links test idea'), [], 'an idea is not a feeling');
is_deeply(subs::health_feeling_actions('links_test_walk'), [], 'a walk is not a feeling');

my $map = subs::health_feeling_action_map();
ok(ref $map eq 'HASH' && ref $map->{'links_test_feel'} eq 'ARRAY', 'the page map carries the feeling');
is($map->{'links_test_feel'}[0]{'app'}, 'links_test_walk', 'and its action');

my $speech = subs::health_feeling_links({ feeling => 'links test feel' });
ok($speech->{'ok'}, 'the read answers a feeling');
like($speech->{'speech'}, qr/Links Test Walk/, 'and names the action');
my $reverse = subs::health_feeling_links({ doing => 'links test walk' });
ok($reverse->{'ok'}, 'the read answers an action');
like($reverse->{'speech'}, qr/Links Test Feel/, 'and names the feeling');
ok(!subs::health_feeling_links({})->{'ok'}, 'a read with no name is refused');

# ------------------------------------------------------------- the tool
my $fallback = read_file("$root/perl/gb/03_engines_and_tools.pl");
like($fallback, qr/name => 'feel_actions'/, 'the fallback carries the tool');
like($fallback, qr/read the actions linked to a feeling/, 'with its read description');
my $generated = read_file("$root/perl/gb/guide_tools_generated.pl");
like($generated, qr/name => 'feel_actions'/, 'the generated module carries it');
my $source = read_file("$root/perl/gb/guide_tools.jawncode");
like($source, qr/\(define-capability \(feel_actions\)/, 'the jawncode declares it');
like($source, qr/\(tool "feel_actions"/, 'as a tool call');

my $part29 = read_file("$root/lib/JawnOS/Manager/Part29.pm");
like($part29, qr/if \(\$name eq 'feel_actions'\)/, 'the executor has its branch');
like($part29, qr/health_feeling_links/, 'and calls the read');
like($part29, qr/media_unlock_open\(\$c, 'health'\)/, 'the screen path checks the Health padlock');

# ------------------------------------------------------------- the page
my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
like($controller, qr/feeling_actions => \(\$permissive \? &subs::health_feeling_action_map\(\) : \{\}\)/,
	'the page passes the feeling-action map');
my $template = read_file("$root/templates/apps/health.html.ep");
like($template, qr/id="health_feeling_actions"/, 'the template emits the map');
my $js = read_file("$root/public/js/manager/health.js");
like($js, qr/function healthLoadFeelingActions/, 'the script loads the map');
like($js, qr/healthFeelingActions\[r\.kind\]/, 'and names the links beside a feeling');
like($js, qr/healthT\('Linked'\)/, 'with a translated label');

my $help = read_file("$root/perl/help/topics_apps.pl") . read_file("$root/perl/help/topics_people.pl");
like($help, qr/Now names those actions beside it|names those linked actions beside a recent feeling/,
	'the help says where the links appear');
my $relational = read_file("$root/public/js/manager/relational.js");
like($relational, qr/function relationalDetailsLinksHtml/, 'the Relational Details panel has a links section');
like($relational, qr/relational_details_links/, 'with its class');
my $part23 = read_file("$root/lib/JawnOS/Manager/Part23.pm");
like($part23, qr/linked => &subs::ui\('Linked'\)/, 'the workspace labels the section');
like($help, qr/Details shows the links this construct has/, 'and the Relational help says what Details shows');
my $doc = read_file("$root/docs/affect-roadmap.md");
like($doc, qr/HealthLinks\.pm/, 'the affect roadmap names the read');
like($doc, qr/feel_actions/, 'and the tool');

done_testing();
