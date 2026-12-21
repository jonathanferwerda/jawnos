# tests-for: lib/JawnOS/Domain/GuideNews.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    one hundred news questions: published articles in their
#           window (the homepage's own rule), latest and lists by
#           category, search over title, teaser and cleaned body text,
#           category counts, one article read whole and unpublished ones
#           named by status, publication counts, expiring soon, drafts
#           and reviews. Plus declaration, route, controller, browser
#           branch and read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-newsq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, text_colour text, background_colour text, manager_file text, status text, title text, warranty text, image text, teaser text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $row_n = 0;
sub article {
	my ($fields) = @_;
	$row_n++;
	my %row = (
		uuid => 'news-' . $row_n, timestamp => $now, server_time => $now, category => 'promo',
		content => '', text_colour => '', background_colour => '', manager_file => '',
		status => 'publish', title => '', warranty => '', image => '', teaser => '', ost => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into magazine (uuid, timestamp, server_time, category, content, text_colour, background_colour, manager_file, status, title, warranty, image, teaser, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid timestamp server_time category content text_colour background_colour manager_file status title warranty image teaser ost),
	);
	return $row{'uuid'};
}
my $n1 = article({ category => 'promo', title => 'Morning bulletin', teaser => 'Alpha lead', content => '<p>Alpha story text about testing.</p>', warranty => ts(2026, 12, 7, 10), timestamp => ts(2026, 11, 7, 10) });
my $n2 = article({ category => 'food', title => 'Market report', teaser => 'Beta lead', content => '<p>Beta story about markets and recipes.</p>', warranty => ts(2026, 12, 5, 10), timestamp => ts(2026, 11, 5, 10) });
my $n3 = article({ category => 'promo', title => 'Old bulletin', teaser => 'Expired lead', content => '<p>Expired story text.</p>', warranty => ts(2026, 11, 6, 10), timestamp => ts(2026, 10, 20, 10) });
my $n4 = article({ category => 'promo', title => 'Future bulletin', teaser => 'Future lead', content => '<p>Future story text.</p>', warranty => ts(2026, 12, 8, 10), timestamp => ts(2026, 11, 8, 10) });
my $n5 = article({ category => 'food', title => 'Draft story', teaser => 'Gamma lead', content => '<p>Gamma draft text about testing.</p>', status => 'draft', warranty => ts(2026, 12, 1, 10), timestamp => ts(2026, 11, 6, 10) });
my $n6 = article({ category => 'promo', title => 'Review story', teaser => 'Delta lead', content => '<p>Delta review text.</p>', status => 'review', warranty => ts(2026, 12, 2, 10), timestamp => ts(2026, 11, 4, 10) });
my $n7 = article({ category => 'promo', title => 'Recanted story', teaser => 'Epsilon lead', content => '<p>Epsilon recanted text.</p>', status => 'recanted', warranty => '', timestamp => ts(2026, 10, 1, 10) });
my $n8 = article({ category => 'food', title => 'Weekend recipes', teaser => 'Zeta lead', content => '<p>Zeta recipes for testing kitchens.</p>', warranty => ts(2026, 11, 30, 10), timestamp => ts(2026, 11, 1, 10) });

local *subs::rightNow = sub { $now };

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads = (
	# latest and lists (1-25)
	[ 'What is the latest news?', qa({ mode => 'latest' }), qr/Latest articles \(3\): Nov 07, 2026 Morning bulletin \(promo\); Nov 05, 2026 Market report \(food\); Nov 01, 2026 Weekend recipes \(food\)/ ],
	[ 'What is the top story?', qa({ mode => 'latest', count => 1 }), qr/Latest articles \(3\): Nov 07, 2026 Morning bulletin/ ],
	[ 'Show the news.', qa({ mode => 'list' }), qr/Articles \(3\): Nov 07, 2026 Morning bulletin/ ],
	[ 'Show the promo news.', qa({ mode => 'list', category => 'promo' }), qr/Articles \(1\): Nov 07, 2026 Morning bulletin \(promo\)\./ ],
	[ 'Show the food news.', qa({ mode => 'list', category => 'food' }), qr/Articles \(2\): Nov 05, 2026 Market report \(food\); Nov 01, 2026 Weekend recipes \(food\)/ ],
	[ 'Show the travel news.', qa({ mode => 'list', category => 'travel' }), qr/No articles are published right now/ ],
	[ 'Show two articles.', qa({ mode => 'list', count => 2 }), qr/Articles \(3\): .*; and 1 more/ ],
	[ 'Show twenty articles.', qa({ mode => 'list', count => 20 }), qr/Weekend recipes/ ],
	[ 'What headlines are in the magazine?', qa({ mode => 'latest', count => 20 }), qr/Morning bulletin.*Market report.*Weekend recipes/s ],
	[ 'What is new in the magazine?', qa({ mode => 'latest' }), qr/Morning bulletin/ ],
	[ 'Show the promo headlines.', qa({ mode => 'latest', category => 'promo' }), qr/Morning bulletin/ ],
	[ 'Show the food headlines.', qa({ mode => 'latest', category => 'food' }), qr/Market report/ ],
	[ 'List the published articles.', qa({ mode => 'list' }), qr/\(3\):/ ],
	[ 'List the promo articles.', qa({ mode => 'list', category => 'promo', count => 20 }), qr/Morning bulletin/ ],
	[ 'List the food articles.', qa({ mode => 'list', category => 'food', count => 20 }), qr/Weekend recipes/ ],
	[ 'What are the newest headlines?', qa({ mode => 'latest', count => 2 }), qr/Morning bulletin.*Market report.*and 1 more/s ],
	[ 'Show one article only.', qa({ mode => 'list', count => 1 }), qr/Articles \(3\): Nov 07, 2026 Morning bulletin \(promo\); and 2 more/ ],
	[ 'What published news is there?', qa({ mode => 'list' }), qr/Market report/ ],
	[ 'What promo news is published?', qa({ mode => 'list', category => 'promo' }), qr/Morning bulletin/ ],
	[ 'What food news is published?', qa({ mode => 'list', category => 'food' }), qr/Weekend recipes/ ],
	[ 'List articles in the Promo category, capitalised.', qa({ mode => 'list', category => 'Promo' }), qr/Morning bulletin/ ],
	[ 'List articles in the FOOD category, shouted.', qa({ mode => 'list', category => 'FOOD' }), qr/Market report/ ],
	[ 'What is in the magazine today?', qa({ mode => 'latest' }), qr/Morning bulletin/ ],
	[ 'Show the latest promo article.', qa({ mode => 'latest', category => 'promo' }), qr/Morning bulletin \(promo\)\./ ],
	[ 'Show the latest food article.', qa({ mode => 'latest', category => 'food' }), qr/Market report \(food\)/ ],
	# search (26-45)
	[ 'Search the news for alpha.', qa({ mode => 'search', q => 'alpha' }), qr/1 match for alpha: Nov 07, 2026 Morning bulletin/ ],
	[ 'Search the news for testing.', qa({ mode => 'search', q => 'testing' }), qr/2 matches for testing: Nov 07, 2026 Morning bulletin.*Nov 01, 2026 Weekend recipes/s ],
	[ 'Search the news for markets.', qa({ mode => 'search', q => 'markets' }), qr/Market report/ ],
	[ 'Search the news for recipes.', qa({ mode => 'search', q => 'recipes' }), qr/2 matches for recipes/ ],
	[ 'Search the news for bulletin.', qa({ mode => 'search', q => 'bulletin' }), qr/1 match for bulletin/ ],
	[ 'Search the news for zzznope.', qa({ mode => 'search', q => 'zzznope' }), qr/No articles match zzznope/ ],
	[ 'Search the news for expired.', qa({ mode => 'search', q => 'Expired' }), qr/No articles match Expired/ ],
	[ 'Search the news for future.', qa({ mode => 'search', q => 'Future' }), qr/No articles match Future/ ],
	[ 'Search the food news for recipes.', qa({ mode => 'search', q => 'recipes', category => 'food' }), qr/2 matches for recipes/ ],
	[ 'Search the promo news for recipes.', qa({ mode => 'search', q => 'recipes', category => 'promo' }), qr/No articles match recipes/ ],
	[ 'Search the news for beta.', qa({ mode => 'search', q => 'Beta' }), qr/Market report/ ],
	[ 'Search the news for zeta.', qa({ mode => 'search', q => 'Zeta' }), qr/Weekend recipes/ ],
	[ 'Search the news for one hit with count one.', qa({ mode => 'search', q => 'testing', count => 1 }), qr/2 matches for testing: .*; and 1 more/s ],
	[ 'Search the news with no words named.', qa({ mode => 'search' }), qr/Name the words to search the news for/ ],
	[ 'Search the news for the morning lead.', qa({ mode => 'search', q => 'Alpha lead' }), qr/Morning bulletin/ ],
	[ 'Search the news for gamma.', qa({ mode => 'search', q => 'Gamma' }), qr/No articles match Gamma/ ],
	[ 'Search the news for delta.', qa({ mode => 'search', q => 'Delta' }), qr/No articles match Delta/ ],
	[ 'Search the news for epsilon.', qa({ mode => 'search', q => 'Epsilon' }), qr/No articles match Epsilon/ ],
	[ 'Search the news for story.', qa({ mode => 'search', q => 'story' }), qr/2 matches for story/ ],
	[ 'Search the news for text.', qa({ mode => 'search', q => 'text' }), qr/1 match for text/ ],
	# categories (46-55)
	[ 'What news categories are there?', qa({ mode => 'categories' }), qr/Categories: food \(2\), promo \(1\)/ ],
	[ 'Which categories are published?', qa({ mode => 'categories' }), qr/food \(2\)/ ],
	[ 'How many promo articles are published?', qa({ mode => 'categories' }), qr/promo \(1\)/ ],
	[ 'How many food articles are published?', qa({ mode => 'categories' }), qr/food \(2\)/ ],
	[ 'Are there travel articles published?', qa({ mode => 'categories' }), qr/Categories:/ ],
	[ 'What categories does the magazine have now?', qa({ mode => 'categories' }), qr/promo \(1\)/ ],
	[ 'List the categories with counts.', qa({ mode => 'categories' }), qr/food \(2\), promo \(1\)/ ],
	[ 'Which category has the most articles?', qa({ mode => 'categories' }), qr/food \(2\)/ ],
	[ 'Is promo a category here?', qa({ mode => 'categories' }), qr/promo/ ],
	[ 'Is travel a category here?', qa({ mode => 'categories' }), qr/Categories: food \(2\), promo \(1\)\./ ],
	# one article (56-70)
	[ 'Read the latest article.', qa({ mode => 'article' }), qr/^Morning bulletin \(promo, Nov 07, 2026\): Alpha story text about testing\./ ],
	[ 'Read the market report.', qa({ mode => 'article', uuid => $n2 }), qr/^Market report \(food, Nov 05, 2026\): Beta story about markets and recipes\./ ],
	[ 'Read the draft story.', qa({ mode => 'article', uuid => $n5 }), qr/Draft story is draft/ ],
	[ 'Read the review story.', qa({ mode => 'article', uuid => $n6 }), qr/Review story is review/ ],
	[ 'Read the recanted story.', qa({ mode => 'article', uuid => $n7 }), qr/Recanted story is recanted/ ],
	[ 'Read the old bulletin.', qa({ mode => 'article', uuid => $n3 }), qr/Old bulletin is published but out of its window/ ],
	[ 'Read the future bulletin.', qa({ mode => 'article', uuid => $n4 }), qr/Future bulletin is published but out of its window/ ],
	[ 'Read the recipes article by words.', qa({ mode => 'article', q => 'recipes' }), qr/^Market report/ ],
	[ 'Read a zzznope article.', qa({ mode => 'article', q => 'zzznope' }), qr/No article matches that/ ],
	[ 'Read an article that is not there.', qa({ mode => 'article', uuid => 'no-such-article' }), qr/No article matches that/ ],
	[ 'Read the weekend recipes.', qa({ mode => 'article', uuid => $n8 }), qr/^Weekend recipes \(food, Nov 01, 2026\): Zeta recipes for testing kitchens\./ ],
	[ 'Read the morning bulletin by words.', qa({ mode => 'article', q => 'Morning' }), qr/^Morning bulletin/ ],
	[ 'Read the draft by its words.', qa({ mode => 'article', q => 'Gamma' }), qr/^Draft story is draft/ ],
	[ 'Read the expired one by its words.', qa({ mode => 'article', q => 'Expired' }), qr/^Old bulletin is published but out of its window/ ],
	[ 'Read the future one by its words.', qa({ mode => 'article', q => 'Future' }), qr/^Future bulletin is published but out of its window/ ],
	# counts (71-80)
	[ 'How many articles are published?', qa({ mode => 'counts' }), qr/3 published articles, 1 draft, 1 in review, 1 recanted, 0 expiring within a week/ ],
	[ 'How many drafts are there?', qa({ mode => 'counts' }), qr/1 draft/ ],
	[ 'How many articles are in review?', qa({ mode => 'counts' }), qr/1 in review/ ],
	[ 'How many articles are recanted?', qa({ mode => 'counts' }), qr/1 recanted/ ],
	[ 'How many articles expire within a week?', qa({ mode => 'counts' }), qr/0 expiring within a week/ ],
	[ 'Article counts, in words.', qa({ mode => 'counts' }), qr/3 published articles/ ],
	[ 'How many magazine articles in all by status?', qa({ mode => 'counts' }), qr/1 in review, 1 recanted/ ],
	[ 'How many published articles at the end of October?', { timestamp => ts(2026, 10, 31, 12), mode => 'counts' }, qr/1 published article/ ],
	[ 'How many published articles on November 8?', { timestamp => ts(2026, 11, 8, 12), mode => 'counts' }, qr/published articles/ ],
	[ 'How many articles expire this month?', qa({ mode => 'counts' }), qr/expiring within a week/ ],
	# expiring (81-90)
	[ 'What expires within a week?', qa({ mode => 'expiring' }), qr/Nothing published expires within a week/ ],
	[ 'What expires this month?', qa({ mode => 'expiring', period => 'this month' }), qr/Expiring this month: Weekend recipes \(expires Nov 30, 2026\)/ ],
	[ 'What expires in December?', qa({ mode => 'expiring', period => 'next month' }), qr/Morning bulletin \(expires Dec 07, 2026\)/ ],
	[ 'What expires soonest?', qa({ mode => 'expiring', period => 'this month' }), qr/Weekend recipes/ ],
	[ 'What expires last month?', qa({ mode => 'expiring', period => 'last month' }), qr/Nothing published expires last month/ ],
	[ 'What expires today?', qa({ mode => 'expiring', period => 'today' }), qr/Nothing published expires today/ ],
	[ 'What expires this year, soonest first?', qa({ mode => 'expiring', period => 'this year', count => 1 }), qr/Weekend recipes \(expires Nov 30, 2026\)/ ],
	[ 'How many articles expire this month?', qa({ mode => 'expiring', period => 'this month', count => 20 }), qr/Weekend recipes/ ],
	[ 'What expires next month?', qa({ mode => 'expiring', period => 'next month' }), qr/Market report \(expires Dec 05, 2026\)/ ],
	[ 'What expires in a banana period?', qa({ mode => 'expiring', period => 'banana' }), qr/Nothing published expires|Expiring/ ],
	# drafts and review (91-100)
	[ 'What drafts are waiting?', qa({ mode => 'drafts' }), qr/Drafts \(1\): Nov 06, 2026 Draft story/ ],
	[ 'What is in review?', qa({ mode => 'review' }), qr/Reviews \(1\): Nov 04, 2026 Review story/ ],
	[ 'List my drafts.', qa({ mode => 'drafts' }), qr/Draft story/ ],
	[ 'List articles in review.', qa({ mode => 'review' }), qr/Review story/ ],
	[ 'Show one draft.', qa({ mode => 'drafts', count => 1 }), qr/Drafts \(1\)/ ],
	[ 'Show one review.', qa({ mode => 'review', count => 1 }), qr/Reviews \(1\)/ ],
	[ 'What drafts are there, in words?', qa({ mode => 'drafts' }), qr/Drafts \(1\):/ ],
	[ 'What reviews are there, in words?', qa({ mode => 'review' }), qr/Reviews \(1\):/ ],
	[ 'A news mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that news question/ ],
	[ 'Search with no words, again.', qa({ mode => 'search', q => '' }), qr/Name the words to search the news for/ ],
);

is(scalar @reads, 100, 'the hundred news statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_news_answer($args);
	my $refused = ($args->{'mode'} // '') eq 'teleport'
		|| (($args->{'mode'} // '') eq 'search' && !length(($args->{'q'} // '') . ($args->{'search'} // '')));
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'news_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds news_query');
like($tool->{'desc'} // '', qr/published articles in their window/, 'its words name the published window');
ok($tool && ($tool->{'args'} // {})->{'category'}, 'it takes a category');
my ($fallback) = grep { ($_->{'name'} // '') eq 'news_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('news_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/news_query'}, 'action_37734', 'the news route names its action');
ok(defined &main::Manager::action_37734, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/news_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'news_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/news_query => \{ path => '\/manager\/help\/news_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?news_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/news_query');
$c->req->url->query({ mode => 'latest', timestamp => $now });
&main::Manager::action_37734($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Morning bulletin/, 'with the newest article');

$c = $controller->('/manager/help/news_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37734($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
