# tests-for: lib/JawnOS/Domain/GuideDevice.pm lib/JawnOS/Domain/Web.pm lib/JawnOS/Platform/Shell.pm lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/GuideContract.pm lib/JawnOS/Manager/Part29.pm perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl scripts/accessibility_linux.pl t/2045-guide-device-actions.t
# covers:    The Guide's desktop and phone commands: open_url validates a web
#            address and opens chromium (or the system browser) on the desktop
#            or the phone's open.url bridge on Android; phone screen_context
#            lists node ids and labels; desktop screen_context reads the focused
#            window's text, nodes and bounds through scripts/accessibility_linux.pl;
#            desktop scroll, click and set_text inject through remote_input at the
#            focused window/node; and the Guide executor runs open_url and the
#            screen tools with the platform labels and confirmation hold.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use Socket qw(SOCK_STREAM);
use JawnOSTest;

my $root = root();

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/Loader.pm';
require 'JawnOS/Domain/GuideDevice.pm';
require 'JawnOS/Domain/Web.pm';
require 'JawnOS/Domain/Accessibility.pm';
require 'JawnOS/Platform/Shell.pm';
require "$root/perl/remote_input.pl";
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	guide_device_open_url guide_device_browse guide_device_browse_snapshot
	guide_device_screen_read guide_device_screen_action
	accessibility_screen_context_summary accessibility_action device_call
	device_setter setting_grabber rightNow cache_get cache_set
);

# ------------------------------------------------------------ the browser intent
{
	local *subs::internet_domain_app_map = sub {
		return { 'facebook.com' => 'facebook', 'marketplace.facebook.com' => 'marketplace' };
	};
	my $p = help::open_url_intent_plan('Open chromium and go to facebook');
	ok(ref $p eq 'HASH', 'an open-browser sentence becomes a deterministic plan');
	is($p->{'action'}, 'open_url', 'as the open_url action');
	is($p->{'url'}, 'https://facebook.com', 'resolving the bare name through the domain map');
	is($p->{'browser'}, 'chromium', 'with the named browser');
	ok($p->{'final'}, 'and the reply is final');
	my $planned = help::guide_intent_plan('Open chromium and go to facebook');
	is($planned->{'action'}, 'open_url', 'the full intent chain reaches the open_url plan');

	$p = help::open_url_intent_plan('Open chromium');
	ok(ref $p eq 'HASH', 'opening chromium alone becomes a deterministic plan');
	is($p->{'action'}, 'open_url', 'as the open_url action');
	is($p->{'browser'}, 'chromium', 'naming chromium');
	ok(!exists $p->{'url'}, 'with no address');
	ok($p->{'final'}, 'and the reply is final');
	$planned = help::guide_intent_plan('open the chrome browser.');
	is($planned->{'action'}, 'open_url', 'a bare browser sentence reaches the open_url plan');
	is($planned->{'browser'}, 'chrome', 'and keeps the browser name');

	$p = help::open_url_intent_plan('go to facebook.com');
	is($p->{'url'}, 'https://facebook.com', 'a bare domain opens as https');
	ok(!exists $p->{'browser'}, 'with no browser named, the system opener is used');

	$p = help::open_url_intent_plan('open https://example.com/feed in firefox');
	is($p->{'url'}, 'https://example.com/feed', 'a full URL keeps its path');
	is($p->{'browser'}, 'firefox', 'and its named browser');

	$p = help::open_url_intent_plan('open the jawnos browser');
	ok(ref $p eq 'HASH', 'opening the JawnOS browser becomes a deterministic plan');
	is($p->{'browser'}, 'jawnos-browse', 'naming the JawnOS browser');
	ok(!exists $p->{'url'}, 'with no address');
	$p = help::open_url_intent_plan('open the jawnos browser and go to example.com');
	is($p->{'browser'}, 'jawnos-browse', 'the JawnOS browser with an address');
	is($p->{'url'}, 'https://example.com', 'opening the site there');

	ok(!defined help::open_url_intent_plan('open music'), 'opening an ordinary app is not an open_url plan');

	my $sitemap = help::browser_sitemap_intent_plan('go to tubi and find the red green show season 1 episode 4');
	ok(ref $sitemap eq 'HASH', 'a find on a known site becomes a deterministic sitemap plan');
	is($sitemap->{'action'}, 'browser', 'as the browser action');
	is($sitemap->{'do'}, 'sitemap', 'using the sitemap lookup');
	is($sitemap->{'site'}, 'tubitv.com', 'mapping tubi to its domain');
	is($sitemap->{'query'}, 'the red green show season 1 episode 4', 'keeping the title in the person\'s words');
	ok($sitemap->{'final'}, 'and the reply is final');
	is($sitemap->{'season'}, 1, 'and a named season rides with the plan');
	is($sitemap->{'episode'}, 4, 'and the named episode');
	ok(!exists $sitemap->{'play'}, 'but a find does not ask to play');
	my $watch = help::browser_sitemap_intent_plan('go to tubi and watch the red green show season 1 episode 4');
	ok(ref $watch eq 'HASH', 'a watch sentence also becomes a sitemap plan');
	is($watch->{'play'}, 1, 'with play asked for');
	is($watch->{'episode'}, 4, 'and its episode');
	my $sx = help::browser_sitemap_intent_plan('play the red green show s01e04 on tubi');
	is($sx->{'season'}, 1, 'an S01E04 title carries its season');
	is($sx->{'episode'}, 4, 'and its episode');
	is($sx->{'play'}, 1, 'and play');
	my $movie = help::browser_sitemap_intent_plan('watch Coraline on tubitv.com');
	is($movie->{'play'}, 1, 'watching a film asks to play it');
	ok(!exists $movie->{'episode'}, 'with no episode named');
	my $sitemap_planned = help::guide_intent_plan('go to tubi and find the red green show season 1 episode 4');
	is($sitemap_planned->{'action'}, 'browser', 'the full intent chain reaches the browser sitemap plan');
	is($sitemap_planned->{'do'}, 'sitemap', 'with do sitemap');
	is($sitemap_planned->{'site'}, 'tubitv.com', 'and the mapped site');
	my $on_sitemap = help::browser_sitemap_intent_plan('find Coraline on tubi');
	is($on_sitemap->{'site'}, 'tubitv.com', 'a title search on a known site also maps its alias');
	is($on_sitemap->{'query'}, 'Coraline', 'keeping the title');
	my $domain_sitemap = help::browser_sitemap_intent_plan('open tubitv.com and find Coraline');
	is($domain_sitemap->{'site'}, 'tubitv.com', 'a dotted site domain is used as given');
	ok(!defined help::browser_sitemap_intent_plan('go to flurb and find Coraline'), 'an unknown bare site is left for the model');
	ok(!defined help::browser_sitemap_intent_plan('go to facebook and find Dave Raes'), 'a mapped bare site is not forced into a sitemap lookup');
	ok(!defined help::browser_sitemap_intent_plan('go to tubi'), 'a bare site with no find is not a sitemap plan');

	# A follow-up turn counts as a browser turn without naming the browser.
	ok(help::browser_question_asked('now play episode 4'), 'a follow-up naming an episode is a browser turn');
	ok(help::browser_question_asked('scroll down'), 'and so is a scrolling follow-up');
	ok(help::browser_question_asked('go back'), 'and going back');
	ok(help::browser_question_asked('what is on the browser page'), 'and naming the browser page');
	ok(!help::browser_question_asked('play music'), 'playing music is not a browser turn');
	ok(!help::browser_question_asked('what is the weather tomorrow'), 'and neither is the weather');

	# The previous exchange working the browser counts, bounded to that exchange.
	my $prev_browser = [
		{ role => 'user', content => 'go to tubi and find the red green show' },
		{ role => 'assistant', content => '{"action":"browser","do":"sitemap","site":"tubitv.com"}' },
		{ role => 'tool', content => 'Browser page: The Red Green Show (https://tubitv.com/); 3 controls.' },
		{ role => 'assistant', content => 'Opened the show. Say the episode when you are ready.' },
		{ role => 'user', content => 'play episode 4' },
	];
	ok(help::browser_transcript_asked($prev_browser), 'a follow-up after a browser exchange is a browser turn');
	ok(help::browser_transcript_asked([ @{$prev_browser}[0 .. $#{$prev_browser} - 1] ]),
		'and the browser steps inside the current turn are seen too');
	my $stale_browser = [
		{ role => 'user', content => 'open tubi' },
		{ role => 'assistant', content => '{"action":"browser","do":"open","url":"https://tubitv.com"}' },
		{ role => 'user', content => 'thanks. what is the weather' },
		{ role => 'assistant', content => 'Sunny.' },
		{ role => 'user', content => 'play some music' },
	];
	ok(!help::browser_transcript_asked($stale_browser), 'a browser exchange two turns back no longer counts');
	ok(!help::browser_transcript_asked('not a transcript'), 'and a non-array transcript never counts');

	# The focus gate: weak browsing signals belong to the WebUI page when one
	# is in front; explicit browser words and a focused browser window win.
	ok(!help::guide_browser_turn('scroll down', [], 0, 'mail', undef),
		'a weak follow-up in front of a WebUI window is not a browser turn');
	ok(!help::guide_browser_turn('scroll down', [], 1, '', undef),
		'and the same with an attached WebUI page');
	ok(help::guide_browser_turn('scroll down', [], 1, 'mail', 1),
		'but a focused browser window wins over the WebUI');
	ok(help::guide_browser_turn('click it in the browser', [], 1, 'mail', undef),
		'and explicit browser words win too');
	ok(help::guide_browser_turn('play episode 4', [], 0, '', undef),
		'with no WebUI in front a weak follow-up is a browser turn');
	ok(help::guide_browser_turn('play episode 4', [], 0, 'jawnos-browse', undef),
		'and when the browser itself is the front app');
	ok(!help::guide_browser_turn('play episode 4', [], 0, 'internet', undef),
		'but not from the Internet window in the WebUI');
	ok(!help::guide_browser_turn('now episode 4', $prev_browser, 1, 'mail', undef),
		'a transcript follow-up also yields to the WebUI in front');
	ok(help::guide_browser_turn('now episode 4', $prev_browser, 1, 'mail', 1),
		'unless the browser window is focused');
	ok(!help::guide_browser_turn('what is the weather', [], 0, '', 1),
		'an unrelated question is not a browser turn even when focused');
}

# ------------------------------------------------------------ open_url: desktop
{
	my (@spawned, %have);
	local $JawnOS::Platform::Shell::TOOL_LOOKUP = sub {
		my ($name) = @_;
		return $have{$name} ? "/usr/bin/$name" : undef;
	};
	local $JawnOS::Platform::Shell::SPAWN = sub {
		my ($argv) = @_;
		push @spawned, [ @{$argv} ];
		return 1;
	};
	local $JawnOS::Platform::Shell::OPEN_COMMAND = '/usr/bin/xdg-open';
	local *subs::device_setter = sub { 'computer' };

	%have = (chromium => 1);
	my $r = subs::guide_device_open_url({ url => 'facebook.com', browser => 'chromium' });
	ok($r->{'ok'}, 'desktop open_url opens a bare host');
	is($r->{'url'}, 'https://facebook.com', 'with https added');
	is($r->{'browser'}, 'chromium', 'and names the browser');
	is_deeply($spawned[-1], [ '/usr/bin/chromium', 'https://facebook.com' ],
		'launching chromium with the URL as one argument');
	like($r->{'speech'}, qr/Opened https:\/\/facebook\.com in chromium/, 'and says what it did');

$r = subs::guide_device_open_url({ browser => 'chromium' });
ok($r->{'ok'}, 'desktop open_url with only a browser opens the browser');
is_deeply($spawned[-1], [ '/usr/bin/chromium' ],
	'launching chromium with no URL argument');
like($r->{'speech'}, qr/^Opened chromium\.$/, 'and says it opened chromium');

	my $before = scalar @spawned;
	$r = subs::guide_device_open_url({ url => 'https://example.com/path?q=1' });
	ok($r->{'ok'}, 'open_url with no browser opens the full URL');
	is_deeply($spawned[-1], [ '/usr/bin/xdg-open', 'https://example.com/path?q=1' ],
		'through the system opener');
	is(scalar @spawned, $before + 1, 'one launch');

	$r = subs::guide_device_open_url({ url => 'javascript:alert(1)' });
	ok(!$r->{'ok'}, 'a javascript URL is refused');
	like($r->{'error'}, qr/only open an http or https address/, 'with a clear reason');
	$r = subs::guide_device_open_url({ url => 'file:///etc/passwd' });
	ok(!$r->{'ok'}, 'a file URL is refused');
	$r = subs::guide_device_open_url({ url => 'not a url' });
	ok(!$r->{'ok'}, 'words that are not an address are refused');
	$r = subs::guide_device_open_url({});
	ok(!$r->{'ok'}, 'a missing address asks');
	like($r->{'speech'}, qr/Which address/i, 'for the address');

	%have = (chromium => 1);
	$r = subs::guide_device_open_url({ url => 'https://facebook.com', browser => 'brave' });
	ok(!$r->{'ok'}, 'a named browser that is not installed fails');
	like($r->{'error'}, qr/could not open brave/, 'and names the browser');

	%have = ('jawnos-browse' => 1);
	$r = subs::guide_device_open_url({ url => 'facebook.com', browser => 'jawnos-browse' });
	ok($r->{'ok'}, 'desktop open_url opens the JawnOS browser');
	is_deeply($spawned[-1], [ '/usr/bin/jawnos-browse', '--url', 'https://facebook.com' ],
		'through the browser\'s --url flag');
	like($r->{'speech'}, qr/Opened https:\/\/facebook\.com in jawnos-browse/,
		'and names the JawnOS browser');
}

# ------------------------------------------------------------ open_url: phone
{
	my @calls;
	local *subs::device_setter = sub { 'mobile' };
	local *subs::device_call = sub {
		my ($method, $args, $wait) = @_;
		push @calls, [ $method, { %{ ref $args eq 'HASH' ? $args : {} } }, $wait ];
		return { ok => 1 };
	};
	my $r = subs::guide_device_open_url({ url => 'facebook.com', browser => 'chromium' });
	ok($r->{'ok'}, 'phone open_url opens the address through the bridge');
	is($r->{'target'}, 'phone', 'and names the phone target');
	is($calls[-1]->[0], 'open.url', 'through the open.url bridge method');
	is($calls[-1]->[1]->{'url'}, 'https://facebook.com', 'with the normalized URL');

	local *subs::device_call = sub { return undef };
	$r = subs::guide_device_open_url({ url => 'https://facebook.com' });
	ok(!$r->{'ok'}, 'a missing phone bridge is a failure');
	like($r->{'error'}, qr/bridge did not answer/, 'with a clear message');

	local *subs::device_call = sub { return { ok => 0, error => 'no_browser' } };
	$r = subs::guide_device_open_url({ url => 'https://facebook.com' });
	ok(!$r->{'ok'}, 'a bridge refusal is a failure');
	like($r->{'error'}, qr/no_browser/, 'carrying the bridge error');
}

# ------------------------------------------------------------ phone screen summary nodes
{
	my $summary = subs::accessibility_screen_context_summary({
		package => 'com.facebook.katana',
		window_title => 'Facebook',
		line_count => 2,
		text => "Feed\nPicture from Joe",
		nodes => [
			{ id => 'n7', role => 'image button', content_description => 'Picture from Joe' },
			{ id => 'n8', text => 'Like' },
			{ role => 'button', text => 'No id is skipped' },
		],
	});
	like($summary, qr/\[n7\] image button "Picture from Joe"/,
		'phone screen context lists a node id, role and accessible label');
	like($summary, qr/\[n8\] "Like"/, 'and a node with only text');
	unlike($summary, qr/No id is skipped/, 'a node with no id is not offered');
}

# ------------------------------------------------------------ desktop screen read
{
	my $probe = {
		ok => 1, service_connected => 1, package => 'chromium', app => 'Chromium',
		window_title => 'Facebook', line_count => 2,
		text => "Feed\nPicture from Joe",
		window_bounds => [ 0, 0, 1280, 800 ],
		nodes => [
			{ id => 'd1', role => 'image', name => 'Picture from Joe', desc => '', text => '',
			  left => 100, top => 200, right => 300, bottom => 400 },
			{ id => 'd2', role => 'push button', name => 'Sign in', desc => '', text => '',
			  left => 10, top => 10, right => 90, bottom => 40 },
		],
	};
	local *subs::device_setter = sub { 'computer' };
	local *subs::accessibility_linux_capture = sub { return { ok => 0, error => 'No X11 display is available on this machine.' }; };
	local *subs::accessibility_linux_probe = sub { return $probe };

	my $r = subs::guide_device_screen_read({});
	ok($r->{'ok'}, 'desktop screen_context reads the focused window');
	is($r->{'target'}, 'desktop', 'naming the desktop target');
	ok($r->{'volatile'}, 'marked volatile');
	like($r->{'speech'}, qr/On the desktop's screen: Facebook \(Chromium\)/,
		'with the window title and app');
	like($r->{'speech'}, qr/2 lines visible/, 'and the line count');
	like($r->{'speech'}, qr/\[d1\] image "Picture from Joe"/,
		'and the node id an action can name');
	like($r->{'speech'}, qr/\[d2\] push button "Sign in"/, 'and the next node');

	local *subs::accessibility_linux_probe = sub {
		return { ok => 0, service_connected => 0, error => 'AT-SPI2 accessibility bus is not available' };
	};
	$r = subs::guide_device_screen_read({});
	ok(!$r->{'ok'}, 'an unavailable desktop reader is a failure');
	like($r->{'error'}, qr/No X11 display|accessibility bus is not available/i, 'with its error');
}

# ------------------------------------------------------------ desktop actions
{
	my $probe = {
		ok => 1, service_connected => 1, package => 'chromium', app => 'Chromium',
		window_title => 'Facebook', line_count => 1, text => 'Feed',
		window_bounds => [ 0, 0, 1280, 800 ],
		nodes => [
			{ id => 'd1', role => 'image', name => 'Picture from Joe',
			  left => 100, top => 200, right => 300, bottom => 400 },
			{ id => 'd2', role => 'entry', name => 'Search',
			  left => 10, top => 10, right => 90, bottom => 40 },
		],
	};
	my (@batches, @backends);
	local *subs::device_setter = sub { 'computer' };
	local *subs::accessibility_linux_capture = sub { return { ok => 0, error => 'No X11 display is available on this machine.' }; };
	local *subs::accessibility_linux_probe = sub { return $probe };
	local *remote_input::backend = sub { 'xdotool' };
	local *remote_input::screen_geometry = sub { [ 1280, 800 ] };
	local *remote_input::inject_batch = sub {
		my ($backend, $batch) = @_;
		push @backends, $backend;
		push @batches, [ map { [ @{$_} ] } @{$batch} ];
		return scalar @{$batch};
	};

	my $r = subs::guide_device_screen_action({ action => 'scroll_forward' });
	ok($r->{'ok'}, 'desktop scroll_forward runs');
	is_deeply($batches[-1], [
		[ 'move', 640, 400, 1280, 800 ],
		[ 'wheel', 3, 0 ],
	], 'moving to the focused window centre and scrolling down');

	$r = subs::guide_device_screen_action({ action => 'scroll_backward' });
	ok($r->{'ok'}, 'desktop scroll_backward runs');
	is_deeply($batches[-1][1], [ 'wheel', -3, 0 ], 'scrolling up');

	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'd1' });
	ok($r->{'ok'}, 'desktop click runs for a node id');
	is($r->{'matched'}, 'd1', 'and reports the matched node');
	is_deeply($batches[-1], [
		[ 'move', 200, 300, 1280, 800 ],
		[ 'mousedown', 'left' ], [ 'mouseup', 'left' ],
	], 'clicking the centre of the node');

	$r = subs::guide_device_screen_action({ action => 'set_text', resource_id => 'd2', text => 'hello' });
	ok($r->{'ok'}, 'desktop set_text runs');
	is_deeply($batches[-1][0], [ 'move', 50, 25, 1280, 800 ],
		'focusing the named node first');
	is_deeply($batches[-1][3], [ 'type', 'hello' ], 'then typing the text');

	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'd99999999' });
	ok(!$r->{'ok'}, 'a stale node id fails closed');
	like($r->{'error'}, qr/no longer on the desktop/, 'naming the stale node');

	$r = subs::guide_device_screen_action({ action => 'back' });
	ok(!$r->{'ok'}, 'a phone-only action is refused on the desktop');

	$probe = { ok => 0, service_connected => 0, error => 'AT-SPI2 accessibility bus is not available' };
	$r = subs::guide_device_screen_action({ action => 'click', resource_id => 'd12345678' });
	ok(!$r->{'ok'}, 'a click without the desktop reader fails');
	like($r->{'error'}, qr/desktop accessibility service is not available|screen reader is not available|No X11 display|accessibility bus is not available/i,
		'with a clear reader error');

	# The phone path delegates to the Android bridge action.
	local *subs::device_setter = sub { 'mobile' };
	my @mcalls;
	local *subs::accessibility_action = sub {
		my ($args) = @_;
		push @mcalls, { %{ $args || {} } };
		return { ok => 1, action => 'scroll_forward' };
	};
	$r = subs::guide_device_screen_action({ action => 'scroll_forward' });
	ok($r->{'ok'}, 'the phone path delegates to accessibility_action');
	is($mcalls[-1]->{'action'}, 'scroll_forward', 'with the same action');
}

# ------------------------------------------------------------ Guide executor and contract
{
	package DeviceGuideCtl;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub session { return undef }
	sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
}

{
	my $c = DeviceGuideCtl->new(param => {});
	my $a = subs::guide_contract_normalize({
		verb => 'act', do => 'open_url', url => 'facebook.com', browser => 'chromium',
	});
	ok(scalar(grep { ($_->{'name'} // '') eq 'open_url' } @gb::guide_tools),
		'open_url is in the Guide tool registry');

	my $b = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'open', url => 'https://example.com/', new_tab => 0,
	});
	is($b->{'action'}, 'browser', 'a browser open normalizes to the browser action');
	is($b->{'do'}, 'open', 'with its sub-action');
	is($b->{'new_tab'}, 0, 'and keeps new_tab false so the current tab is reused');
	my $b2 = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'open', url => 'https://example.com/',
		new_tab => JSON::PP::true,
	});
	is($b2->{'new_tab'}, 1, 'and new_tab true as a JSON boolean');

	my $sm = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'sitemap', site => 'tubitv.com',
		query => 'The Red Green Show', season => '1', episode => 4, play => JSON::PP::true,
	});
	is($sm->{'action'}, 'browser', 'a sitemap action normalizes as the browser action');
	is($sm->{'season'}, 1, 'and keeps the named season as a number');
	is($sm->{'episode'}, 4, 'and the named episode');
	is($sm->{'play'}, 1, 'and play as a boolean');

	my $wt = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'wait_for',
		text => 'Now playing', timeout => 9999,
	});
	is($wt->{'do'}, 'wait_for', 'a wait_for action normalizes');
	is($wt->{'text_contains'}, 'Now playing', 'and keeps the text to wait for');
	is($wt->{'timeout'}, 60, 'and clamps the timeout');
	my $sw = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'switch_tab', target => 2,
	});
	is($sw->{'target'}, '2', 'and a tab target by number');
	my $md = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'media', media_action => 'pause',
	});
	is($md->{'media_action'}, 'pause', 'and a media action');
	my $md2 = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'pause',
	});
	is($md2->{'do'}, 'media', 'a bare pause is the media action');
	is($md2->{'media_action'}, 'pause', 'with pause as its media action');
	my $sk = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'media', media_action => 'seek', percent => 50,
	});
	is($sk->{'media_action'}, 'seek', 'and a seek media action');
	is($sk->{'percent'}, 50, 'with its percent');
	is(subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'media', media_action => 'seek',
	})->{'action'}, 'ask', 'a seek with nowhere to go asks');
	my $dl = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'download',
		url => 'example.com/report.pdf', filename => 'report.pdf',
	});
	is($dl->{'do'}, 'download', 'and a download action');
	is($dl->{'url'}, 'example.com/report.pdf', 'with its address');
	is($dl->{'filename'}, 'report.pdf', 'and the name to save as');
	is(subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'download',
	})->{'action'}, 'ask', 'a download with neither address nor control asks');
	my $fd = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'find', query => 'episode',
	});
	is($fd->{'query'}, 'episode', 'and a find query');
	my $tb = subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'tabs',
	});
	is($tb->{'do'}, 'tabs', 'and a tabs listing');
	is(subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'switch_tab',
	})->{'action'}, 'ask', 'a switch with no tab asks');
	is(subs::guide_contract_normalize({
		verb => 'act', do => 'browser', action => 'wait_for',
	})->{'action'}, 'ask', 'and a wait with nothing to wait for asks');

	my @spawned;
	local $JawnOS::Platform::Shell::TOOL_LOOKUP = sub { return $_[0] eq 'chromium' ? '/usr/bin/chromium' : undef };
	local $JawnOS::Platform::Shell::SPAWN = sub { push @spawned, [ @{$_[0]} ]; return 1; };
	local *subs::device_setter = sub { 'computer' };
	my $r = Manager::guide_verb_execute($c, $a);
	ok(ref $r eq 'HASH' && $r->{'ok'}, 'the Guide open_url action runs');
	like($r->{'speech'}, qr/Opened https:\/\/facebook.com in chromium/,
		'and reports the browser');
	is_deeply($spawned[-1], [ '/usr/bin/chromium', 'https://facebook.com' ],
		'launching chromium with the normalized URL');

	# The contract screen read reaches the desktop reader through Part29.
	local *subs::accessibility_linux_probe = sub {
		return {
			ok => 1, service_connected => 1, package => 'chromium', app => 'Chromium',
			window_title => 'Facebook', line_count => 1, text => 'Feed',
			nodes => [ { id => 'd1', role => 'image', name => 'Picture from Joe',
				left => 1, top => 2, right => 101, bottom => 102 } ],
		};
	};
	my $read = Manager::guide_verb_execute($c, { action => 'screen_context' });
	ok(ref $read eq 'HASH' && $read->{'ok'}, 'the Guide screen_context action reads the desktop');
	ok($read->{'volatile'}, 'and stays volatile');
	like($read->{'speech'}, qr/\[d1\] image "Picture from Joe"/,
		'with the node id the model can click');

	# Desktop click is proposed for confirmation with the desktop wording.
	local *subs::setting_grabber = sub {
		my ($h) = @_;
		return 'on' if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
		return '';
	};
	my $held = Manager::guide_verb_execute($c,
		{ action => 'accessibility_action', do => 'click', resource_id => 'd1' },
		{ chip_id => 'desktop-guide-test' });
	ok(ref $held eq 'HASH' && $held->{'confirm'}, 'a desktop click is proposed for confirmation');
	like($held->{'speech'}, qr/use the screen: click d1/,
		'and names the desktop screen rather than the phone');
}

# ------------------------------------------------------------ the JawnOS browser
{
	my $dir = tempdir(CLEANUP => 1);
	my $sock_path = "$dir/browse.sock";
	my $log = "$dir/requests.jsonl";
	local $ENV{'JAWNOS_BROWSE_SOCKET'} = $sock_path;
	require IO::Socket::UNIX;
	my $server = IO::Socket::UNIX->new(
		Type => SOCK_STREAM, Local => $sock_path, Listen => 5,
	) or die "cannot listen on $sock_path: $!";
	my $read_snap = sub {
		my (%over) = @_;
		return {
			ok => 1, url => 'https://example.com/', title => 'Probe Page',
			loading => JSON::PP::false, text => 'Hello browser page',
			truncated => JSON::PP::false,
			controls => [
				{ key => 'f1', role => 'textbox', label => 'Search', field => 1, value => 'Donnie' },
				{ key => 'b1', role => 'button', label => 'Search', field => 0 },
				{ key => 'b2', role => 'link', label => 'Donnie Darko', field => 0,
				  href => 'https://tubitv.com/movies/1' },
				{ key => 'b3', role => 'button', label => 'Delete', field => 0 },
			],
			%over,
		};
	};
	my $pid = fork();
	die "fork failed: $!" unless defined $pid;
	if ($pid == 0) {
		$SIG{TERM} = sub { exit 0 };
		open my $lf, '>>', $log or exit 1;
		my $n = 0;
		while (my $conn = $server->accept()) {
			my $line = <$conn>;
			last unless defined $line;
			my $req = eval { JSON::PP->new->decode($line) } || {};
			print {$lf} JSON::PP->new->canonical->encode($req) . "\n";
			$lf->flush if $lf->can('flush');
			my $cmd = $req->{'cmd'} // '';
			my $ans;
			if ($cmd eq 'read') {
				$ans = $read_snap->();
			} elsif ($cmd eq 'fill' || $cmd eq 'type') {
				$ans = $read_snap->(
					action => $cmd, target => $req->{'target'},
					label => 'Search',
					controls => [
						{ key => 'f1', role => 'textbox', label => 'Search', field => 1,
						  value => $req->{'text'} },
					],
				);
			} elsif ($cmd eq 'hover') {
				$ans = $read_snap->(action => 'hover', target => $req->{'target'},
					label => 'Donnie Darko');
			} elsif ($cmd eq 'select') {
				$ans = $read_snap->(
					action => 'select', target => $req->{'target'}, label => 'Quality',
					controls => [
						{ key => 'f1', role => 'select', label => 'Quality', field => 1,
						  value => 'hd',
						  options => [ { label => 'Auto', value => 'auto' },
							       { label => 'HD', value => 'hd', selected => 1 } ] },
					],
				);
			} elsif ($cmd eq 'key') {
				$ans = $read_snap->(action => 'key', key => $req->{'key'},
					mods => ref $req->{'mods'} eq 'ARRAY' ? $req->{'mods'} : []);
			} elsif ($cmd eq 'click') {
				if (($req->{'target'} // '') eq 'b3') {
					$ans = { ok => 0, error => 'That control looks destructive ("Delete"); I will not press it without the person\'s confirmation.' };
				} elsif (($req->{'target'} // '') eq 'b2') {
					my $exp = ref $req->{'expect'} eq 'HASH' ? $req->{'expect'} : {};
					my $miss = [];
					push @{$miss}, 'title_contains' if defined $exp->{'title_contains'}
						&& index('donnie darko on tubi', lc($exp->{'title_contains'})) < 0;
					push @{$miss}, 'text_contains' if defined $exp->{'text_contains'}
						&& index('watch donnie darko now', lc($exp->{'text_contains'})) < 0;
					$ans = $read_snap->(
						action => 'click', target => 'b2', label => 'Donnie Darko',
						title => 'Donnie Darko on Tubi', url => 'https://tubitv.com/movies/1',
						text => 'Watch Donnie Darko now',
						(@{$miss} ? (verified => 0, verify_miss => $miss) : (verified => 1, verify_miss => [])),
					);
				} else {
					$ans = $read_snap->(action => 'click', target => 'b1', label => 'Search');
				}
			} elsif ($cmd eq 'open' || $cmd eq 'search') {
				my $url = $cmd eq 'open' ? $req->{'url'}
					: 'https://duckduckgo.com/?q=' . ($req->{'query'} // '');
				$ans = $read_snap->(
					action => $cmd, url => $url,
					title => $cmd eq 'search' ? 'Search results' : 'Opened page',
					text => 'Page body',
				);
			} elsif ($cmd eq 'scroll') {
				$ans = $read_snap->(action => 'scroll',
					direction => $req->{'direction'}, amount => $req->{'amount'});
			} elsif ($cmd =~ /^(?:back|forward|reload)$/) {
				$ans = $read_snap->(action => $cmd);
			} elsif ($cmd eq 'ping') {
				$ans = { ok => 1 };
			} else {
				$ans = { ok => 0, error => 'unknown command' };
			}
			print $conn JSON::PP->new->canonical->encode($ans) . "\n";
			close $conn;
			last if ++$n >= 14;
		}
		close $lf;
		exit 0;
	}
	close $server;
	my $stop = sub {
		return unless defined $pid && $pid > 0;
		kill 'TERM', $pid;
		waitpid($pid, 0);
		$pid = undef;
	};
	my $read_requests = sub {
		open my $fh, '<', $log or return [];
		return [ map { eval { JSON::PP->new->decode($_) } || {} } grep { length } <$fh> ];
	};
	my $ok_guard = eval {
		my $r = subs::guide_device_browse({ do => 'read' });
		ok(ref $r eq 'HASH' && $r->{'ok'}, 'browser read answers from the running window');
		ok($r->{'volatile'}, 'and the page snapshot is volatile');
		like($r->{'speech'}, qr/^Browser page: Probe Page \(https:\/\/example\.com\/\); 4 controls\.$/,
			'with a short page summary for the step observation');
		my $snap = subs::guide_device_browse_snapshot({});
		ok(ref $snap eq 'HASH' && $snap->{'ok'}, 'the prompt snapshot reads the same page');
		like($snap->{'prompt'}, qr/^BROWSER PAGE - .*\nTitle: Probe Page\nURL: https:\/\/example\.com\/\nLoading: no\nControls \(use the key as target\):\n/s,
			'and builds the system-prompt block');
		like($snap->{'prompt'}, qr/\[f1\] textbox "Search" = "Donnie"/,
			'with the keyed text field and its value');
		like($snap->{'prompt'}, qr/\[b2\] link "Donnie Darko" -> https:\/\/tubitv\.com\/movies\/1/,
			'and a keyed link with its address');
		like($snap->{'prompt'}, qr/Visible text:\nHello browser page/,
			'and the visible page text');

		my $filled = subs::guide_device_browse({ do => 'fill', target => 'f1', text => 'Donnie Darko' });
		ok($filled->{'ok'}, 'browser fill sends the field key and text');
		like($filled->{'speech'}, qr/^Filled f1\..*Browser page: Probe Page/s, 'and reports the fill');
		my $clicked = subs::guide_device_browse({
			do => 'click', target => 'b2',
			expect => { title_contains => 'Donnie Darko' },
		});
		ok($clicked->{'ok'}, 'browser click on a result runs');
		like($clicked->{'speech'}, qr/^Clicked b2 "Donnie Darko"\. .*Browser page: Donnie Darko on Tubi.*Expected state seen\.$/s,
			'and the expectation is reported as seen');
		my $missed = subs::guide_device_browse({
			do => 'click', target => 'b2',
			expect => { text_contains => 'not there' },
		});
		ok($missed->{'ok'}, 'a missed expectation still reports the page');
		like($missed->{'speech'}, qr/Expected state not seen \(text_contains\)/,
			'and names the missed expectation');
		my $denied = subs::guide_device_browse({ do => 'click', target => 'b3' });
		ok(!$denied->{'ok'}, 'a destructive control is refused');
		like($denied->{'speech'}, qr/destructive/, 'with its reason');
		my $searched = subs::guide_device_browse({ do => 'search', query => 'Donnie Darko Tubi' });
		ok($searched->{'ok'}, 'browser search runs');
		like($searched->{'speech'}, qr/^Searched the web\. .*Search results/s, 'and names the results page');
		my $opened = subs::guide_device_browse({ do => 'open', url => 'example.com' });
		ok($opened->{'ok'}, 'browser open normalises the address');
		my $scrolled = subs::guide_device_browse({ do => 'scroll', direction => 'up', amount => 5 });
		ok($scrolled->{'ok'}, 'browser scroll runs');
		like($scrolled->{'speech'}, qr/^Scrolled up 5\./, 'and reports the direction and steps');
		my $hovered = subs::guide_device_browse({ do => 'hover', target => 'b2' });
		ok($hovered->{'ok'}, 'browser hover runs');
		like($hovered->{'speech'}, qr/^Hovered b2 "Donnie Darko"\./, 'and names the hovered control');
		my $selected = subs::guide_device_browse({ do => 'select', target => 'f1', text => 'HD' });
		ok($selected->{'ok'}, 'browser select chooses an option');
		like($selected->{'speech'}, qr/^Selected f1\./, 'and reports the list');
		my $keyed = subs::guide_device_browse({ do => 'key', key => 'Enter', mods => 'shift' });
		ok($keyed->{'ok'}, 'browser key sends a key');
		like($keyed->{'speech'}, qr/^Pressed enter\./, 'and names the key');
		my $no_key = subs::guide_device_browse({ do => 'key' });
		ok(!$no_key->{'ok'}, 'a key action without a key fails');
		like($no_key->{'speech'}, qr/Which key should I press\?/, 'asking which key');
		local *subs::web_sitemap_lookup = sub {
			my ($site, $query) = @_;
			if ($query =~ /Coraline/i) {
				my $m = { url => 'https://tubitv.com/movies/667315/coraline',
					title => 'Coraline', score => 100, exact => 1 };
				return { ok => 1, site => 'https://tubitv.com', query => $query,
					matches => [ $m ], exact => [ $m ], scanned => 3 };
			}
			my $a = { url => 'https://tubitv.com/movies/526988/deus-ex-machina-the-philosophy-of-donnie-darko',
				title => 'Deus Ex Machina: The Philosophy of Donnie Darko', score => 70, exact => 0 };
			my $b = { url => 'https://tubitv.com/movies/659530/martial-arts-history-museum-biography-donnie-williams',
				title => 'Martial Arts History Museum Biography: Donnie Williams', score => 30, exact => 0 };
			return { ok => 1, site => 'https://tubitv.com', query => $query,
				matches => [ $a, $b ], exact => [], scanned => 12 };
		};
		my $sitemap_exact = subs::guide_device_browse({
			do => 'sitemap', site => 'tubitv.com', query => 'Coraline',
		});
		ok($sitemap_exact->{'ok'}, 'a sitemap exact match opens the page');
		like($sitemap_exact->{'speech'},
			qr/^Sitemap matched "Coraline" on https:\/\/tubitv\.com\. Opened https:\/\/tubitv\.com\/movies\/667315\/coraline\./,
			'and names the match and the opened page');
		my $sitemap_missing = subs::guide_device_browse({
			do => 'sitemap', site => 'tubitv.com', query => 'Donnie Darko',
		});
		ok($sitemap_missing->{'ok'}, 'a sitemap without an exact match still answers');
		like($sitemap_missing->{'speech'},
			qr/^No exact sitemap match for "Donnie Darko" on https:\/\/tubitv\.com\. Closest: "Deus Ex Machina: The Philosophy of Donnie Darko"/,
			'naming the closest matches');
		my $sitemap_no_site = subs::guide_device_browse({ do => 'sitemap', query => 'Coraline' });
		ok(!$sitemap_no_site->{'ok'}, 'a sitemap lookup with no site fails');
		like($sitemap_no_site->{'speech'}, qr/Which site should I look up in its sitemap\?/,
			'asking for the site');
		my $reqs = $read_requests->();
		is($reqs->[0]{'cmd'}, 'read', 'the first request was a read');
		is($reqs->[1]{'cmd'}, 'read', 'the prompt snapshot was a read');
		is($reqs->[2]{'cmd'}, 'fill', 'the fill reached the socket');
		is($reqs->[2]{'target'}, 'f1', 'with the field key');
		is($reqs->[2]{'text'}, 'Donnie Darko', 'and its text');
		is($reqs->[3]{'cmd'}, 'click', 'the click reached the socket');
		is($reqs->[3]{'expect'}{'title_contains'}, 'Donnie Darko', 'with the expectation');
		is($reqs->[4]{'cmd'}, 'click', 'the second click reached the socket');
		is($reqs->[5]{'cmd'}, 'click', 'the destructive click reached the socket');
		is($reqs->[6]{'cmd'}, 'search', 'the search reached the socket');
		is($reqs->[6]{'query'}, 'Donnie Darko Tubi', 'with the query');
		is($reqs->[7]{'cmd'}, 'open', 'the open reached the socket');
		is($reqs->[7]{'url'}, 'https://example.com', 'with the normalised address');
		is($reqs->[8]{'cmd'}, 'scroll', 'the scroll reached the socket');
		is($reqs->[8]{'direction'}, 'up', 'with the direction');
		is($reqs->[8]{'amount'}, 5, 'and the step count');
		is($reqs->[9]{'cmd'}, 'hover', 'the hover reached the socket');
		is($reqs->[9]{'target'}, 'b2', 'with its control');
		is($reqs->[10]{'cmd'}, 'select', 'the select reached the socket');
		is($reqs->[10]{'text'}, 'HD', 'with the option');
		is($reqs->[11]{'cmd'}, 'key', 'the key reached the socket');
		is($reqs->[11]{'key'}, 'enter', 'with the key name');
		is($reqs->[11]{'mods'}[0], 'shift', 'and the shift modifier');
		is($reqs->[12]{'cmd'}, 'open', 'a sitemap exact match opened the browser');
		is($reqs->[12]{'url'}, 'https://tubitv.com/movies/667315/coraline', 'at the sitemap URL');
		my $ctl = DeviceGuideCtl->new(param => {});
		my $verb = Manager::guide_verb_execute($ctl, { action => 'browser', do => 'read' });
		ok(ref $verb eq 'HASH' && $verb->{'ok'}, 'the Guide executor runs the browser action');
		ok($verb->{'volatile'}, 'and keeps the page snapshot volatile');
		like($verb->{'speech'}, qr/^Browser page: Probe Page/, 'and returns a short observation');
		1;
	};
	my $guard_error = $@;
	$stop->();
	die $guard_error unless $ok_guard;

	# No running browser: a read says so, and a failed start is reported.
	{
		local $ENV{'JAWNOS_BROWSE_SOCKET'} = "$dir/missing.sock";
		my $none = subs::guide_device_browse({ do => 'click', target => 'b1' });
		ok(!$none->{'ok'}, 'a browser action with no window fails');
		like($none->{'speech'}, qr/No JawnOS browser window is open/, 'saying to open it first');
		local *JawnOS::Platform::Shell::open_url_in = sub { return 0 };
		my $unavailable = subs::guide_device_browse({ do => 'open', url => 'example.com' });
		ok(!$unavailable->{'ok'}, 'open without a browser and without the launcher fails');
		like($unavailable->{'speech'}, qr/could not start the JawnOS browser/,
			'and says the browser could not start');
	}
}

# ------------------------------------------------------------ sitemap lookup
{
	require IO::Socket::INET;
	my $listen = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1', LocalPort => 0, Listen => 8, ReuseAddr => 1,
	) or die "sitemap test listen: $!";
	my $port = $listen->sockport;
	my $base = "http://127.0.0.1:$port";
	my $pid = fork();
	die "fork failed: $!" unless defined $pid;
	if ($pid == 0) {
		$SIG{TERM} = sub { exit 0 };
		my %pages = (
			'/robots.txt' => [ 'text/plain', "Sitemap: $base/sitemap.xml\n" ],
			'/sitemap.xml' => [ 'application/xml',
				qq{<?xml version="1.0" encoding="UTF-8"?><sitemapindex xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">}
				. qq{<sitemap><loc>$base/sitemaps/movies.xml</loc></sitemap>}
				. qq{<sitemap><loc>$base/sitemaps/person.xml</loc></sitemap></sitemapindex>} ],
			'/sitemaps/movies.xml' => [ 'application/xml',
				qq{<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:video="http://www.google.com/schemas/sitemap-video/1.1">}
				. qq{<url><loc>$base/movies/667315/coraline</loc><video:title><![CDATA[Coraline]]></video:title></url>}
				. qq{<url><loc>$base/movies/1/the-milky-way</loc><video:title><![CDATA[The Milky Way]]></video:title></url>}
				. qq{<url><loc>$base/movies/2/deus-ex-machina-the-philosophy-of-donnie-darko</loc><video:title><![CDATA[Deus Ex Machina: The Philosophy of Donnie Darko]]></video:title></url>}
				. qq{<url><loc>$base/movies/3/martial-arts-history-museum-biography-donnie-williams</loc><video:title><![CDATA[Martial Arts History Museum Biography: Donnie Williams]]></video:title></url>}
				. qq{<url><loc>$base/movies/4/another-film</loc></url>}
				. qq{<url><loc>$base/movies/5/the-quiet-earth</loc><video:title><![CDATA[The Quiet Earth]]></video:title></url></urlset>} ],
			'/sitemaps/person.xml' => [ 'application/xml',
				qq{<?xml version="1.0" encoding="UTF-8"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">}
				. qq{<url><loc>$base/people/someone-else</loc></url></urlset>} ],
		);
		my $served = 0;
		while (my $conn = $listen->accept()) {
			my $request = <$conn>;
			next unless defined $request;
			while (my $h = <$conn>) { last if $h =~ /^\r?\n$/; }
			my ($path) = $request =~ m{^\S+\s+(\S+)};
			$path = '' unless defined $path;
			$path =~ s/\?.*$//;
			my $page = $pages{$path};
			my ($type, $body) = $page ? @{$page} : ('text/plain', 'not found');
			my $code = $page ? '200 OK' : '404 Not Found';
			print $conn "HTTP/1.1 $code\r\nContent-Type: $type\r\nContent-Length: "
				. length($body) . "\r\nConnection: close\r\n\r\n" . $body;
			close $conn;
			last if ++$served >= 80;
		}
		exit 0;
	}
	close $listen;
	my $stop = sub {
		return unless defined $pid && $pid > 0;
		kill 'TERM', $pid;
		waitpid($pid, 0);
		$pid = undef;
	};
	my $guard = eval {
		my $blocked = subs::web_sitemap_lookup($base, 'Coraline');
		ok(!$blocked->{'ok'}, 'the public guard refuses a loopback sitemap');
		{
			local *subs::url_public_http_ok = sub { 1 };
			my $r = subs::web_sitemap_lookup($base, 'Coraline');
			ok($r->{'ok'}, 'the sitemap lookup reads robots and the sitemap index');
			is($r->{'site'}, $base, 'naming the site origin');
			is(scalar @{ $r->{'exact'} }, 1, 'finding one exact title match');
			is($r->{'exact'}[0]{'url'}, "$base/movies/667315/coraline", 'with its URL');
			is($r->{'exact'}[0]{'title'}, 'Coraline', 'and the title from the sitemap');
			my $slug = subs::web_sitemap_lookup($base, 'Another Film');
			is(scalar @{ $slug->{'exact'} }, 1, 'a URL slug names an entry with no video title');
			is($slug->{'exact'}[0]{'url'}, "$base/movies/4/another-film", 'at the slug URL');
			my $season = subs::web_sitemap_lookup($base, 'The Quiet Earth season 2 episode 3');
			ok($season->{'ok'}, 'a season and episode qualifier still finds the title');
			is(scalar @{ $season->{'exact'} }, 1, 'with one exact match');
			is($season->{'exact'}[0]{'title'}, 'The Quiet Earth', 'for the title without the qualifier');
			is($season->{'query'}, 'The Quiet Earth season 2 episode 3', 'keeping the person\'s query in the answer');
			my $milky = subs::web_sitemap_lookup($base, 'Milky Way');
			is(scalar @{ $milky->{'exact'} }, 1, 'an exact title ignores a leading article');
			my $none = subs::web_sitemap_lookup($base, 'Donnie Darko');
			is(scalar @{ $none->{'exact'} }, 0, 'a missing title has no exact match');
			ok(scalar @{ $none->{'matches'} } >= 2, 'but names the closest entries');
			like($none->{'matches'}[0]{'title'}, qr/Donnie Darko/, 'the best match first');
			my $empty = subs::web_sitemap_lookup($base, 'Zzzz Qqqq');
			ok($empty->{'ok'}, 'a title with no matches still answers');
			is(scalar @{ $empty->{'matches'} }, 0, 'with an empty list');
			ok(!subs::web_sitemap_lookup('', 'Coraline')->{'ok'}, 'a missing site is refused');
			ok(!subs::web_sitemap_lookup('ftp://example.com', 'Coraline')->{'ok'}, 'a non-http site is refused');
			ok(!subs::web_sitemap_lookup($base, '')->{'ok'}, 'a missing title is refused');
			# The lookups above filled the 10-minute answer cache. With the test
			# server stopped, only a cache hit can still answer.
			$stop->();
			my $cached = subs::web_sitemap_lookup($base, 'coraline');
			ok($cached->{'ok'}, 'a repeated sitemap lookup answers with the server stopped');
			ok($cached->{'cached'}, 'and marks the result as cached');
			is($cached->{'query'}, 'coraline', 'returning the query the caller asked');
			is($cached->{'exact'}[0]{'url'}, "$base/movies/667315/coraline", 'with the same exact match');
			my $other_site = subs::web_sitemap_lookup('http://localhost:' . $port, 'Coraline');
			ok(!$other_site->{'cached'}, 'a different site is not served from another site\'s cache');
			ok(!$other_site->{'ok'}, 'and tries the site itself');
			my $uncached = subs::web_sitemap_lookup($base, 'Never Asked Before');
			ok(!$uncached->{'ok'}, 'an uncached query still needs the site');
		}
		1;
	};
	my $guard_error = $@;
	$stop->();
	die $guard_error unless $guard;
}

# ------------------------------------------------------------ sitemap watch
# One sitemap action opens the title, chooses the named episode on the page
# (season list first), and presses play when asked.
{
	my $dir = tempdir(CLEANUP => 1);
	my $sock_path = "$dir/browse.sock";
	my $log = "$dir/requests.jsonl";
	local $ENV{'JAWNOS_BROWSE_SOCKET'} = $sock_path;
	require IO::Socket::UNIX;
	my $server = IO::Socket::UNIX->new(
		Type => SOCK_STREAM, Local => $sock_path, Listen => 5,
	) or die "cannot listen on $sock_path: $!";
	my $pid = fork();
	die "fork failed: $!" unless defined $pid;
	if ($pid == 0) {
		$SIG{TERM} = sub { exit 0 };
		open my $lf, '>>', $log or exit 1;
		my $page = '';
		my $snap = sub {
			my (%over) = @_;
			return { ok => 1, url => 'https://example.com/', title => 'Page',
				loading => JSON::PP::false, text => 'Page text', truncated => JSON::PP::false,
				controls => [], %over };
		};
		my $season_opts = [
			{ label => 'Season 1', value => '1' },
			{ label => 'Season 2', value => '2', selected => 1 },
		];
		my $show_s2 = sub { return $snap->(title => 'The Red Green Show', controls => [
			{ key => 'f1', role => 'select', label => 'Season', field => 1, value => '2', options => $season_opts },
			{ key => 'b1', role => 'link', label => 'Season 2 Episode 4', field => 0 },
			{ key => 'b2', role => 'link', label => 'Season 1 Episode 3', field => 0 },
		]); };
		my $show_s1 = sub { return $snap->(title => 'The Red Green Show', controls => [
			{ key => 'b1', role => 'link', label => 'Season 2 Episode 4', field => 0 },
			{ key => 'b2', role => 'link', label => 'Season 1 Episode 3', field => 0 },
			{ key => 'b3', role => 'link', label => 'Season 1 Episode 4', field => 0 },
			{ key => 'b4', role => 'link', label => 'S01E05', field => 0 },
		]); };
		my $quiet = sub { return $snap->(title => 'The Quiet Earth', controls => [
			{ key => 'f1', role => 'select', label => 'Season', field => 1, value => '1',
			  options => [ { label => 'Season 1', value => '1', selected => 1 }, { label => 'Season 2', value => '2' } ] },
			{ key => 'b1', role => 'link', label => 'Season 1 Episode 4', field => 0 },
		]); };
		my $n = 0;
		while (my $conn = $server->accept()) {
			my $line = <$conn>;
			last unless defined $line;
			my $req = eval { JSON::PP->new->decode($line) } || {};
			print {$lf} JSON::PP->new->canonical->encode($req) . "\n";
			$lf->flush if $lf->can('flush');
			my $cmd = $req->{'cmd'} // '';
			my $ans;
			if ($cmd eq 'open') {
				my $url = $req->{'url'} // '';
				if ($url =~ /red-green/) { $page = 'show_s2'; $ans = $show_s2->(); $ans->{'action'} = 'open'; $ans->{'url'} = $url; }
				elsif ($url =~ /quiet/) { $page = 'quiet'; $ans = $quiet->(); $ans->{'action'} = 'open'; $ans->{'url'} = $url; }
				elsif ($url =~ /coraline/) { $page = 'coraline'; $ans = $snap->(action => 'open', url => $url, title => 'Coraline', controls => [
					{ key => 'b1', role => 'button', label => 'Watch Now', field => 0 },
					{ key => 'b2', role => 'link', label => 'Trailer', field => 0 },
				]); }
				else { $ans = $snap->(action => 'open', url => $url); }
			} elsif ($cmd eq 'select') {
				if ($page eq 'show_s2') { $page = 'show_s1'; $ans = $show_s1->(); }
				else { $ans = $quiet->(); }
				$ans = { %{$ans}, action => 'select', target => $req->{'target'} };
			} elsif ($cmd eq 'scroll') {
				$ans = $page eq 'quiet' ? $quiet->() : $show_s1->();
				$ans = { %{$ans}, action => 'scroll', direction => $req->{'direction'}, amount => $req->{'amount'} };
			} elsif ($cmd eq 'click') {
				my $target = $req->{'target'} // '';
				if ($target eq 'b3') {
					$page = 'episode';
					$ans = $snap->(action => 'click', target => 'b3', label => 'Season 1 Episode 4',
						title => 'The Red Green Show S1E4', url => 'https://tubitv.com/shows/red-green/s01e04',
						controls => [
							{ key => 'b1', role => 'button', label => 'Watch Now', field => 0 },
							{ key => 'b2', role => 'link', label => 'Trailer', field => 0 },
						]);
				} elsif ($target eq 'b1' && ($page eq 'episode' || $page eq 'coraline')) {
					$ans = $snap->(action => 'click', target => 'b1', label => 'Watch Now',
						title => $page eq 'episode' ? 'Playing S1E4' : 'Playing Coraline',
						text => 'Now playing', controls => []);
				} else {
					$ans = { ok => 0, error => 'unexpected click' };
				}
			} elsif ($cmd eq 'read') {
				$ans = $page eq 'quiet' ? $quiet->() : $show_s1->();
			} else {
				$ans = { ok => 0, error => 'unknown command' };
			}
			print $conn JSON::PP->new->canonical->encode($ans) . "\n";
			close $conn;
			last if ++$n >= 24;
		}
		close $lf;
		exit 0;
	}
	close $server;
	my $stop = sub {
		return unless defined $pid && $pid > 0;
		kill 'TERM', $pid;
		waitpid($pid, 0);
		$pid = undef;
	};
	my $read_requests = sub {
		open my $fh, '<', $log or return [];
		return [ map { eval { JSON::PP->new->decode($_) } || {} } grep { length } <$fh> ];
	};
	local *subs::web_sitemap_lookup = sub {
		my ($site, $query) = @_;
		my ($url, $title) =
			$query =~ /Quiet/i ? ('https://tubitv.com/shows/quiet-earth', 'The Quiet Earth')
			: $query =~ /Coraline/i ? ('https://tubitv.com/movies/667315/coraline', 'Coraline')
			: ('https://tubitv.com/shows/red-green', 'The Red Green Show');
		my $m = { url => $url, title => $title, score => 100, exact => 1 };
		return { ok => 1, site => 'https://tubitv.com', query => $query,
			matches => [ $m ], exact => [ $m ], scanned => 3 };
	};
	my $ok_guard = eval {
		my $watch = subs::guide_device_browse({
			do => 'sitemap', site => 'tubitv.com', query => 'The Red Green Show season 1 episode 4',
			season => 1, episode => 4, play => 1,
		});
		ok(ref $watch eq 'HASH' && $watch->{'ok'}, 'a watch sitemap request answers');
		like($watch->{'speech'}, qr/^Sitemap matched "The Red Green Show" on https:\/\/tubitv\.com\. Selected season 1 episode 4 "Season 1 Episode 4"\. Pressed play\. /,
			'and reports the season, the episode chosen and play pressed');
		is($watch->{'sitemap'}{'played'}, 1, 'and marks the sitemap result as played');
		is($watch->{'sitemap'}{'episode_control'}{'key'}, 'b3', 'with the episode control that was clicked');
		is($watch->{'sitemap'}{'episode'}, 4, 'and the episode it chose');

		my $missing = subs::guide_device_browse({
			do => 'sitemap', site => 'tubitv.com', query => 'The Quiet Earth',
			season => 1, episode => 9,
		});
		ok(ref $missing eq 'HASH' && $missing->{'ok'}, 'a missing episode still answers with the opened page');
		like($missing->{'speech'}, qr/I could not find season 1 episode 9 on the opened page\./,
			'and says so instead of guessing');
		ok(!$missing->{'sitemap'}{'played'}, 'and does not claim to have played');

		my $film = subs::guide_device_browse({
			do => 'sitemap', site => 'tubitv.com', query => 'Coraline', play => 1,
		});
		ok(ref $film eq 'HASH' && $film->{'ok'}, 'watching a film answers');
		like($film->{'speech'}, qr/^Sitemap matched "Coraline" .*Pressed play\. /,
			'and presses play on the film page with no episode named');

		my $words = subs::guide_device_browse({
			do => 'sitemap', site => 'tubitv.com', query => 'The Red Green Show S01E04',
		});
		ok(ref $words eq 'HASH' && $words->{'ok'}, 'season and episode in the title words alone also answer');
		like($words->{'speech'}, qr/Selected season 1 episode 4 "Season 1 Episode 4"\./,
			'choosing the episode from the words');
		ok($words->{'speech'} !~ /Pressed play/, 'without pressing play when play was not asked for');

		my $reqs = $read_requests->();
		is($reqs->[0]{'cmd'}, 'open', 'the watch opened the title page first');
		is($reqs->[1]{'cmd'}, 'select', 'then set the season list');
		is($reqs->[1]{'target'}, 'f1', 'on the season control');
		is($reqs->[1]{'text'}, 'Season 1', 'to the named season');
		is($reqs->[2]{'cmd'}, 'click', 'then clicked the episode');
		is($reqs->[2]{'target'}, 'b3', 'by its snapshot key');
		is($reqs->[3]{'cmd'}, 'click', 'and finally pressed play');
		is($reqs->[3]{'target'}, 'b1', 'on the Watch Now control');
		1;
	};
	my $guard_error = $@;
	$stop->();
	die $guard_error unless $ok_guard;
}

# ------------------------------------------------------------ tabs, wait, find, media
{
	my $dir = tempdir(CLEANUP => 1);
	my $sock_path = "$dir/browse.sock";
	my $log = "$dir/requests.jsonl";
	local $ENV{'JAWNOS_BROWSE_SOCKET'} = $sock_path;
	require IO::Socket::UNIX;
	my $server = IO::Socket::UNIX->new(
		Type => SOCK_STREAM, Local => $sock_path, Listen => 5,
	) or die "cannot listen on $sock_path: $!";
	my $pid = fork();
	die "fork failed: $!" unless defined $pid;
	if ($pid == 0) {
		$SIG{TERM} = sub { exit 0 };
		open my $lf, '>>', $log or exit 1;
		my @tabs = (
			{ title => 'Tubi', url => 'https://tubitv.com/' },
			{ title => 'The Red Green Show', url => 'https://tubitv.com/shows/1' },
			{ title => 'News', url => 'https://example.com/news' },
		);
		my $cur = 0;
		my $playing = 0;
		my $snap = sub {
			my (%over) = @_;
			my @tab_list = map {
				{ index => $_, title => $tabs[$_]{'title'}, url => $tabs[$_]{'url'},
				  active => ($_ == $cur ? JSON::PP::true : JSON::PP::false) }
			} 0 .. $#tabs;
			return { ok => 1,
				url => $tabs[$cur]{'url'}, title => $tabs[$cur]{'title'},
				loading => JSON::PP::false, truncated => JSON::PP::false,
				text => $cur == 1 ? 'Season 1 Episode 4 now playing' : 'Page text',
				controls => [ { key => 'b1', role => 'button', label => 'Play', field => 0 } ],
				media => [ { kind => 'video', label => 'Show', paused => $playing ? 0 : 1,
					muted => 0, time => 42, duration => 1800 } ],
				tabs => \@tab_list, %over };
		};
		my $n = 0;
		while (my $conn = $server->accept()) {
			my $line = <$conn>;
			last unless defined $line;
			my $req = eval { JSON::PP->new->decode($line) } || {};
			print {$lf} JSON::PP->new->canonical->encode($req) . "\n";
			$lf->flush if $lf->can('flush');
			my $cmd = $req->{'cmd'} // '';
			my $ans;
			if ($cmd eq 'read' || $cmd eq 'tabs') {
				$ans = $snap->(action => $cmd);
			} elsif ($cmd eq 'switch_tab') {
				$cur = $req->{'target'};
				$ans = $snap->(action => 'switch_tab', tab_index => $cur);
			} elsif ($cmd eq 'new_tab') {
				push @tabs, { title => 'New tab', url => $req->{'url'} // '' };
				$cur = $#tabs;
				$ans = $snap->(action => 'new_tab', tab_index => $cur);
			} elsif ($cmd eq 'close_tab') {
				my $idx = defined $req->{'target'} ? $req->{'target'} : $cur;
				splice(@tabs, $idx, 1);
				$cur = $cur > $#tabs ? $#tabs : $cur;
				$ans = $snap->(action => 'close_tab', tab_index => $idx);
			} elsif ($cmd eq 'wait_for') {
				my $want = ref $req->{'want'} eq 'HASH' ? $req->{'want'} : {};
				my $text = $cur == 1 ? 'Season 1 Episode 4 now playing' : 'Page text';
				my $found = 1;
				foreach my $k (keys %{$want}) {
					if ($k eq 'text_contains') { $found = 0 unless index(lc($text), lc($want->{$k})) >= 0; }
					elsif ($k eq 'label') { $found = 0 unless index('play', lc($want->{$k})) >= 0; }
				}
				$ans = $snap->(action => 'wait_for', found => $found ? 1 : 0,
					waited_ms => $found ? 42 : 15000, want => $want);
			} elsif ($cmd eq 'find') {
				$ans = $snap->(action => 'find', query => $req->{'query'}, matches => 3,
					next => $req->{'next'} ? JSON::PP::true : JSON::PP::false);
			} elsif ($cmd eq 'media') {
				my $a = $req->{'action'} // '';
				$playing = 1 if $a eq 'play';
				$playing = 0 if $a eq 'pause';
				$playing = !$playing if $a eq 'toggle';
				my %extra;
				$extra{'position'} = $req->{'position'} if exists $req->{'position'};
				$extra{'percent'} = $req->{'percent'} if exists $req->{'percent'};
				$ans = $snap->(action => 'media', media_action => $a, %extra);
			} elsif ($cmd eq 'download') {
				my $name = $req->{'filename'} || 'report.pdf';
				$ans = $snap->(action => 'download', url => $req->{'url'} // '',
					download => { filename => $name, path => "Downloads/$name" });
			} else {
				$ans = { ok => 0, error => 'unknown command' };
			}
			print $conn JSON::PP->new->canonical->encode($ans) . "\n";
			close $conn;
			last if ++$n >= 40;
		}
		close $lf;
		exit 0;
	}
	close $server;
	my $stop = sub {
		return unless defined $pid && $pid > 0;
		kill 'TERM', $pid;
		waitpid($pid, 0);
		$pid = undef;
	};
	my $read_requests = sub {
		open my $fh, '<', $log or return [];
		return [ map { eval { JSON::PP->new->decode($_) } || {} } grep { length } <$fh> ];
	};
	my $ok_guard = eval {
		my $tabs = subs::guide_device_browse({ do => 'tabs' });
		ok(ref $tabs eq 'HASH' && $tabs->{'ok'}, 'a tabs listing answers');
		like($tabs->{'speech'}, qr/^Tabs: 0: Tubi \(current\); 1: The Red Green Show; 2: News\./,
			'naming every tab with the current one marked');
		is(scalar @{ $tabs->{'snapshot'}{'tabs'} }, 3, 'and carries the tab strip in the snapshot');
		my $prompt_snap = subs::guide_device_browse_snapshot({});
		like($prompt_snap->{'prompt'}, qr/Tabs \(switch_tab\/new_tab\/close_tab by index or title\):\n  \[0\] Tubi -> https:\/\/tubitv\.com\/ \*current\*/,
			'with the tab strip in the prompt block');
		like($prompt_snap->{'prompt'}, qr/Media \(media action play\/pause\/toggle\/mute\/unmute\/fullscreen\):\n  video "Show" paused, 42s of 1800s/,
			'and the media line');

		my $switched = subs::guide_device_browse({ do => 'switch_tab', target => 1 });
		ok($switched->{'ok'}, 'switching tab runs');
		like($switched->{'speech'}, qr/^Switched to tab 1\. .*Browser page: The Red Green Show/s,
			'and reports the new current page');

		my $waited = subs::guide_device_browse({
			do => 'wait_for', text => 'Now playing', timeout => 20,
		});
		ok($waited->{'ok'}, 'wait_for runs');
		is($waited->{'found'}, 1, 'and passes the found flag through');
		like($waited->{'speech'}, qr/^Found it\./, 'saying it was seen');
		my $unseen = subs::guide_device_browse({ do => 'wait_for', label => 'No Such Button' });
		ok($unseen->{'ok'}, 'a wait that times out still answers');
		is($unseen->{'found'}, 0, 'with found false');
		like($unseen->{'speech'}, qr/^Still not seen after waiting\./, 'and says so');
		my $no_wait = subs::guide_device_browse({ do => 'wait_for' });
		ok(!$no_wait->{'ok'}, 'a wait with nothing to wait for fails');

		my $found = subs::guide_device_browse({ do => 'find', query => 'episode' });
		ok($found->{'ok'}, 'find runs');
		like($found->{'speech'}, qr/^Found 3 matches for "episode"\./, 'and reports the match count');
		is($found->{'matches'}, 3, 'with the count in the result');

		my $paused = subs::guide_device_browse({ do => 'media', media_action => 'pause' });
		ok($paused->{'ok'}, 'a media action runs');
		like($paused->{'speech'}, qr/^Media pause\./, 'and names the action');
		my $bare = subs::guide_device_browse({ do => 'play' });
		ok($bare->{'ok'}, 'a bare play is the media play action');
		like($bare->{'speech'}, qr/^Media play\./, 'and reports play');
		my $bogus = subs::guide_device_browse({ do => 'media', media_action => 'rewind' });
		ok(!$bogus->{'ok'}, 'an unknown media action fails');
		like($bogus->{'speech'}, qr/Which media action/, 'asking which one');
		my $seeked = subs::guide_device_browse({ do => 'media', media_action => 'seek', percent => 50 });
		ok($seeked->{'ok'}, 'a seek runs');
		like($seeked->{'speech'}, qr/^Media seek\./, 'and names the seek');
		is($seeked->{'percent'}, 50, 'with the percent in the result');
		my $noseek = subs::guide_device_browse({ do => 'media', media_action => 'seek' });
		ok(!$noseek->{'ok'}, 'a seek with nowhere to go fails');

		my $downloaded = subs::guide_device_browse({
			do => 'download', url => 'example.com/report.pdf', filename => 'report.pdf',
		});
		ok($downloaded->{'ok'}, 'a download runs');
		like($downloaded->{'speech'}, qr/^Downloading report\.pdf\./, 'and names the file');
		my $no_download = subs::guide_device_browse({ do => 'download' });
		ok(!$no_download->{'ok'}, 'a download with neither address nor control fails');

		my $newtab = subs::guide_device_browse({ do => 'new_tab', url => 'example.com' });
		ok($newtab->{'ok'}, 'a new tab with an address runs');
		like($newtab->{'speech'}, qr/^Opened a new tab\./, 'and reports it');
		my $closed = subs::guide_device_browse({ do => 'close_tab', target => 2 });
		ok($closed->{'ok'}, 'closing a tab runs');
		like($closed->{'speech'}, qr/^Closed tab 2\./, 'and reports it');
		my $no_switch = subs::guide_device_browse({ do => 'switch_tab' });
		ok(!$no_switch->{'ok'}, 'a switch with no tab fails');

		my $reqs = $read_requests->();
		my ($wait_req) = grep { ($_->{'cmd'} // '') eq 'wait_for' } @{$reqs};
		is($wait_req->{'want'}{'text_contains'}, 'Now playing', 'the wait reached the socket as a text condition');
		is($wait_req->{'timeout'}, 20, 'with its timeout');
		my ($media_req) = grep { ($_->{'cmd'} // '') eq 'media' } @{$reqs};
		is($media_req->{'action'}, 'pause', 'and the media action reached the socket');
		my ($new_req) = grep { ($_->{'cmd'} // '') eq 'new_tab' } @{$reqs};
		is($new_req->{'url'}, 'https://example.com', 'and the new tab address was normalised');
		my ($seek_req) = grep { ($_->{'cmd'} // '') eq 'media' && ($_->{'action'} // '') eq 'seek' } @{$reqs};
		is($seek_req->{'percent'}, 50, 'and the seek percent reached the socket');
		my ($dl_req) = grep { ($_->{'cmd'} // '') eq 'download' } @{$reqs};
		is($dl_req->{'url'}, 'https://example.com/report.pdf', 'and the download address was normalised');
		is($dl_req->{'filename'}, 'report.pdf', 'with the save name');
		1;
	};
	my $guard_error = $@;
	$stop->();
	die $guard_error unless $ok_guard;
}

done_testing();
