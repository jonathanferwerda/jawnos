# tests-for: perl/gb/03_engines_and_tools.pl lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Part22.pm lib/JawnOS/Controller/manager_misc8.pm templates/apps/search.html.ep public/js/manager/search.js perl/help/topics_features.pl perl/language/en.pl
# covers:    the Web tab's Images and Videos pills, its date filter, and
#            SafeSearch turning off while the window's private Unlock is live.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::DOM;
use Mojo::URL;
use RepoSource;
use JawnOSTest;

my $root = repo_root();
require "$root/perl/gb/03_engines_and_tools.pl";
require "$root/lib/JawnOS/Manager/Part21.pm";
require "$root/lib/JawnOS/Manager/Part22.pm";

my %engine = map { $_->{'id'} => $_ } @gb::search_engines;

# --- the catalogue carries the verticals and refinements --------------------
for my $id (qw(bing brave duckduckgo google)) {
	ok(($engine{$id}{'image_url'} // '') ne '', "$id has an image vertical");
	ok(($engine{$id}{'video_url'} // '') ne '', "$id has a video vertical");
	ok(($engine{$id}{'safe_param'} // '') ne '', "$id has a SafeSearch parameter");
}
ok(($engine{'bing'}{'date_map'}{'w'} // '') ne '', 'Bing has a date window');
ok(($engine{'searx'}{'safe_param'} // '') ne '', 'SearXNG carries a SafeSearch parameter');

# --- the URL builder picks the vertical and appends refinements -------------
is(Manager::search_engine_url($engine{'bing'}, 'red fox', 'images'),
	'https://www.bing.com/images/search?q=red%20fox', 'Bing images asks its image vertical');
is(Manager::search_engine_url($engine{'duckduckgo'}, 'red fox', 'videos'),
	'https://duckduckgo.com/?q=red%20fox&iax=videos&ia=videos', 'DuckDuckGo videos asks its video vertical');
is(Manager::search_engine_url($engine{'bing'}, 'red fox'),
	'https://www.bing.com/search?q=red%20fox', 'no type is the ordinary web search');
is(Manager::search_engine_refine_url('https://www.google.com/search?q=x', $engine{'google'}, 'w', 1),
	'https://www.google.com/search?q=x&tbs=qdr%3Aw&safe=active', 'the date window and SafeSearch are added');
is(Manager::search_engine_refine_url('https://www.google.com/search?q=x', $engine{'google'}, '', 0),
	'https://www.google.com/search?q=x&safe=off', 'an unlocked window turns SafeSearch off');
is(Manager::search_engine_refine_url('https://www.bing.com/search?q=x', $engine{'bing'}, 'm', 1),
	'https://www.bing.com/search?q=x&filters=ex1%3A%22ez3%22&adlt=strict', "Bing's quoted filter value is escaped");
ok(Manager::search_engine_supports($engine{'bing'}, 'images'), 'Bing answers an image search');
ok(!Manager::search_engine_supports($engine{'wikipedia'}, 'images'), 'Wikipedia is left out of an image search');
ok(Manager::search_engine_supports($engine{'wikipedia'}, 'web'), 'Wikipedia still answers a web search');

# --- the image extractor reads thumbnails, not chrome -----------------------
my $dom = Mojo::DOM->new(
	'<a href="https://page/1" m="{&quot;turl&quot;:&quot;https://img/1.jpg&quot;,&quot;purl&quot;:&quot;https://page/1&quot;,&quot;t&quot;:&quot;Cat&quot;}">'
	. '<img src="https://img/1.jpg" width="200" height="150" alt="Cat"></a>'
	. '<img src="/logo.png" width="20" height="20" alt="Logo">'
	. '<img src="/big.jpg" width="300" height="200" alt="Dog">'
);
my $base = Mojo::URL->new('https://engine.test/images?q=cats');
my @images = Manager::search_image_results($dom, $base);
cmp_ok(scalar @images, '>=', 2, 'the image extractor finds the result thumbnails');
is($images[0]{'image'}, 'https://img/1.jpg', 'the JSON result record is read');
is($images[0]{'url'}, 'https://page/1', 'and carries the page it came from');
ok((grep { ($_->{'image'} // '') eq 'https://engine.test/big.jpg' } @images), 'a relative image is resolved');
ok(!(grep { ($_->{'image'} // '') =~ /logo\.png/ } @images), 'a tiny logo is skipped');

# --- the search helper takes the type, date and safe flag --------------------
my $part22 = read_file("$root/lib/JawnOS/Manager/Part22.pm");
like($part22, qr/sub search_web_matches\(\$q, \$opts = undef\)/, 'search_web_matches takes the refinements');
like($part22, qr/\$type = 'web' unless \$type =~ \/\^\(\?:web\|images\|videos\)\$\/;/, 'the type is clamped');
like($part22, qr/\$date = '' unless \$date =~ \/\^\(\?:h\|d\|w\|m\|y\)\$\/;/, 'the date window is clamped');
like($part22, qr/search_engine_supports\(\$_, \$type\)/, 'an engine without the vertical is skipped');
like($part22, qr/search_engine_refine_url\(\$url, \$engine, \$date, \$safe\)/, 'the engine URL carries the refinements');
like($part22, qr/search_image_results\(\$dom, \$base\)/, 'an image search reads the thumbnails');
like($part22, qr/image => \$image/, 'an image result carries its thumbnail');

# --- the route decides SafeSearch from the private grant --------------------
my $action = read_file("$root/lib/JawnOS/Controller/manager_misc8.pm");
like($action, qr/my \$type = \$c->param\('type'\)/, 'the route reads the media type');
like($action, qr/my \$date = \$c->param\('date'\)/, 'and the date window');
like($action, qr/private_revealed\(\$device\)/, 'SafeSearch follows the private grant');
like($action, qr/safe => \$safe/, 'and rides with the engine call');
like($action, qr/wiki => \(\$wiki_on && \$type eq 'web'/, 'the Wikipedia card belongs to a plain web search');

# --- the window carries the controls ---------------------------------------
my $tpl = read_file("$root/templates/apps/search.html.ep");
like($tpl, qr/id="search_app_web_filter"/, 'the Web tab has its own filter row');
like($tpl, qr/#search_app\.web_mode #search_app_web_filter/, 'shown only on the Web tab');
like($tpl, qr/data-webtype="web"/, 'the Web pill is there');
like($tpl, qr/data-webtype="images"/, 'the Images pill is there');
like($tpl, qr/data-webtype="videos"/, 'the Videos pill is there');
like($tpl, qr/id="search_app_web_date"/, 'the date menu is there');
like($tpl, qr/search\.past_hour/, 'with a past-hour choice');
like($tpl, qr/search\.past_year/, 'and a past-year choice');
like($tpl, qr/id="search_app_safe"/, 'the SafeSearch label is there');
like($tpl, qr/search\.safesearch_off/, 'and reads off when the window opens unlocked');
like($tpl, qr/search_app_image_grid/, 'the image grid style is there');
like($tpl, qr/search_app_subpill/, 'the pill style is there');

# --- the client sends and draws them ---------------------------------------
my $js = read_file("$root/public/js/manager/search.js");
like($js, qr/webtype: 'web'/, 'the window remembers the vertical');
like($js, qr/WEB_TYPE_KEY/, 'the vertical is kept in this browser');
like($js, qr/function saveWebType\(t\)/, 'and saved');
like($js, qr/WEB_DATE_KEY/, 'the date window is kept too');
like($js, qr/function saveWebDate\(d\)/, 'and saved');
like($js, qr/function webPaint\(\)/, 'the filter row is painted');
like($js, qr/toggleClass\('web_mode'/, 'the Web tab owns the row');
like($js, qr/#search_app_web_filter \.search_app_subpill/, 'a pill click changes the vertical');
like($js, qr/#search_app_web_date/, 'a date choice changes the window');
like($js, qr/type: type, date: state\.webdate/, 'both ride with the engine request');
like($js, qr/device_uuid: deviceUuid\(\)/, 'the request names the screen, so the grant answers');
like($js, qr/webSection\(\(data && data\.engines\) \|\| \[\], data && data\.wiki, type\)/, 'the reply is drawn as the chosen vertical');
like($js, qr/function imageTile\(item\)/, 'an image result is a thumbnail tile');
like($js, qr/search_app_image_grid/, 'drawn in a grid');
like($js, qr/engineEnabled\(state\.webtype\)/, 'only an engine with the vertical is asked');
like($js, qr/privatePaint[\s\S]*?webPaint\(\)/, 'a grant change repaints SafeSearch');

# --- the guide and the catalogue say it ------------------------------------
my $help = read_file("$root/perl/help/topics_features.pl");
like($help, qr/Web, Images and Videos choose what is searched/, 'the help topic names the pills');
like($help, qr/SafeSearch is on in a locked window/, 'and the SafeSearch rule');
like($help, qr/'Limit results by date'/, 'and lists the date control');
my $lang = read_file("$root/perl/language/en.pl");
for my $key (qw(search.images search.videos search.any_time search.past_year search.safesearch_on search.safesearch_off)) {
	like($lang, qr/'\Q$key\E' =>/, "the English catalogue has $key");
}

done_testing();
