# tests-for: lib/JawnOS/Domain/GuideDevice.pm lib/JawnOS/Platform/Shell.pm lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/GuideContract.pm lib/JawnOS/Manager/Part29.pm perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl scripts/accessibility_linux.pl t/2045-guide-device-actions.t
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
use JawnOSTest;

my $root = root();

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/Loader.pm';
require 'JawnOS/Domain/GuideDevice.pm';
require 'JawnOS/Domain/Accessibility.pm';
require 'JawnOS/Platform/Shell.pm';
require "$root/perl/remote_input.pl";
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	guide_device_open_url guide_device_screen_read guide_device_screen_action
	accessibility_screen_context_summary accessibility_action device_call
	device_setter setting_grabber rightNow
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

done_testing();
