# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm templates/configure/accessibility_list.html.ep templates/layouts/manager.html.ep public/js/manager/configure/17_accessibility.js public/css/manager.css perl/help/topics_configure.pl
# covers:    the user-facing assistive controls: Read aloud opt-in and speech
#            helper (explicit text, selection snapshot, screen probe, clear
#            fallbacks), assistive display prefs normalization/save/read, the
#            configure route/controller wiring, Manager layout/CSS hooks, the
#            Accessibility template and JS, and the Configure help topic.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Accessibility.pm";
require "$root/lib/JawnOS/Controller/manager_configure4.pm";
subs::preload($_) for qw(rightNow subprocessor device_call remote_relay_request db_select peer_verify peer_allows setting_grabber setting_setter signatorial_designer device_setter log_writer relay_fresh misc_setting say_it accessibility_for);

my $sig_a = 'a' x 32;
my $sig_b = 'b' x 32;

# --- defaults and normalization ----------------------------------------------
my $defaults = subs::accessibility_config_normalize(undef);
is($defaults->{'read_aloud'} ? 1 : 0, 0, 'read_aloud defaults to off');
my $read_on = subs::accessibility_config_normalize({ read_aloud => 'yes' });
is($read_on->{'read_aloud'} ? 1 : 0, 1, 'read_aloud accepts a truthy value');
my $read_off = subs::accessibility_config_normalize({ read_aloud => 0 });
is($read_off->{'read_aloud'} ? 1 : 0, 0, 'read_aloud reads a numeric false back as off');

my $assist_defaults = subs::accessibility_assist_normalize(undef);
is_deeply($assist_defaults, {
	text_size      => 'normal',
	contrast       => 'off',
	reduced_motion => 'off',
}, 'assistive display defaults to normal/off/off');

my $assist_clean = subs::accessibility_assist_normalize({
	text_size      => ' LARGER ',
	contrast       => 'HIGH',
	reduced_motion => 'YES',
});
is_deeply($assist_clean, {
	text_size      => 'larger',
	contrast       => 'high',
	reduced_motion => 'on',
}, 'assistive display values normalize case and whitespace');

my $assist_bad = subs::accessibility_assist_normalize({
	text_size      => 'gigantic',
	contrast       => 'neon',
	reduced_motion => 'maybe',
});
is_deeply($assist_bad, $assist_defaults, 'unknown assistive display values fall back safely');

# --- read_aloud is stored in the per-machine accessibility blob --------------
{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ $a->{'setting'} }; };
	local *subs::setting_setter  = sub { my ($a) = @_; $store{ $a->{'setting'} } = $a->{'value'}; return 1; };
	local *subs::rightNow        = sub { return 1_800_000_000_000 };
	my $saved = subs::accessibility_apply({
		device => $sig_a,
		config => { read_aloud => 1 },
	});
	is($saved->{'ok'}, 1, 'saving a config with read_aloud succeeds');
	my $back = subs::accessibility_for($sig_a);
	is($back->{'read_aloud'} ? 1 : 0, 1, 'read_aloud is read back from the blob');
	my $other = subs::accessibility_for($sig_b);
	is($other->{'read_aloud'} ? 1 : 0, 0, 'another machine keeps its own default');
}

# --- assistive display prefs save/read like other appearance settings -------
{
	my %misc;
	no warnings 'redefine';
	local *subs::misc_setting = sub {
		my ($setting, $device) = @_;
		return $misc{ ($device // '') . '|' . $setting };
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		$misc{ ($a->{'device'} // '') . '|' . $a->{'setting'} } = $a->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	my $saved = subs::accessibility_assist_apply({
		device => $sig_a,
		assist => { text_size => 'Large', contrast => 'high', reduced_motion => 'on' },
	});
	is($saved->{'ok'}, 1, 'assistive display save succeeds');
	is($misc{"$sig_a|assist_text_size"}, 'large', 'text size is stored as a misc setting on the machine row');
	is($misc{"$sig_a|assist_contrast"}, 'high', 'contrast is stored as a misc setting');
	is($misc{"$sig_a|assist_reduced_motion"}, 'on', 'reduced motion is stored as a misc setting');
	my $read = subs::accessibility_assist_for($sig_a);
	is_deeply($read, {
		text_size      => 'large',
		contrast       => 'high',
		reduced_motion => 'on',
	}, 'the pill reads the same assistive display prefs back');
	my $untouched = subs::accessibility_assist_for($sig_b);
	is_deeply($untouched, $assist_defaults, 'another machine reads the defaults');
	my $bad = subs::accessibility_assist_apply({ device => 'not-a-signatorial', assist => {} });
	is($bad->{'ok'}, 0, 'a malformed machine key is refused');
}

# --- read aloud helper --------------------------------------------------------
{
	my @spoken;
	no warnings 'redefine';
	local *subs::say_it = sub { push @spoken, $_[0]; return 1; };
	local *subs::accessibility_bridge_call = sub { return { ok => 0, error => 'unexpected bridge call' } };

	my $res = subs::accessibility_read_aloud({ text => " hello\x07 world\r\n", bridge => 0 });
	is($res->{'ok'}, 1, 'explicit selected text is spoken without a bridge');
	is($res->{'source'}, 'selection', 'explicit text reports the selection source');
	is($res->{'chars'}, 11, 'control characters are stripped and whitespace trimmed');
	is($res->{'words'}, 2, 'the word count is reported');
	is_deeply(\@spoken, ['hello world'], 'the cleaned text is passed to the house voice');

	@spoken = ();
	my $long = 'x' x ($subs::accessibility_read_aloud_cap + 50);
	my $capped = subs::accessibility_read_aloud({ text => $long, bridge => 0 });
	is($capped->{'ok'}, 1, 'long text is spoken');
	is($capped->{'chars'}, $subs::accessibility_read_aloud_cap, 'long text is capped to the read-aloud limit');
	is(length($spoken[0]), $subs::accessibility_read_aloud_cap, 'the voice receives the capped text');

	@spoken = ();
	my $nobridge = subs::accessibility_read_aloud({ text => '', bridge => 0 });
	is($nobridge->{'ok'}, 0, 'empty text without a bridge fails clearly');
	like($nobridge->{'error'}, qr/no selected text to read aloud/i, 'the error names the missing text and bridge');
	is(scalar @spoken, 0, 'nothing is spoken on the no-bridge failure');
}

# Selection snapshot wins over the current screen.
{
	my (@spoken, @methods);
	no warnings 'redefine';
	local *subs::say_it = sub { push @spoken, $_[0]; return 1; };
	local *subs::accessibility_bridge_call = sub {
		my ($method, $args) = @_;
		push @methods, [ $method, $args ];
		return { ok => 1, result => { found => 1, snapshot => { text => ' selected words ' } } }
			if $method eq 'accessibility.snapshot';
		return { ok => 1, result => { service_connected => Mojo::JSON::true(), text => 'screen words' } }
			if $method eq 'accessibility.probe';
		return { ok => 0, error => 'no bridge' };
	};
	my $res = subs::accessibility_read_aloud({ text => '', bridge => 1 });
	is($res->{'ok'}, 1, 'a selection snapshot is read aloud');
	is($res->{'source'}, 'selection', 'the snapshot path reports selection');
	is_deeply(\@spoken, ['selected words'], 'the snapshot text is spoken');
	is_deeply([ map { $_->[0] } @methods ], ['accessibility.snapshot'], 'the screen probe is skipped when a selection exists');
}

# No selection snapshot falls back to the current screen probe.
{
	my (@spoken, @methods);
	no warnings 'redefine';
	local *subs::say_it = sub { push @spoken, $_[0]; return 1; };
	local *subs::accessibility_bridge_call = sub {
		my ($method, $args) = @_;
		push @methods, [ $method, $args ];
		return { ok => 1, result => { found => 0, snapshot => undef } }
			if $method eq 'accessibility.snapshot';
		return { ok => 1, result => { service_connected => Mojo::JSON::true(), text => "screen\nwords here", error => '' } }
			if $method eq 'accessibility.probe';
		return { ok => 0, error => 'no bridge' };
	};
	my $res = subs::accessibility_read_aloud({ text => '', bridge => 1 });
	is($res->{'ok'}, 1, 'the current screen is read aloud when no selection exists');
	is($res->{'source'}, 'screen', 'the probe path reports screen');
	is_deeply(\@spoken, ["screen\nwords here"], 'the current screen text is spoken');
	is_deeply([ map { $_->[0] } @methods ], ['accessibility.snapshot', 'accessibility.probe'], 'the selection snapshot is tried before the probe');
	is($methods[1]->[1]->{'capture_text'}, 1, 'the probe requests screen text');
}

# Clear errors when the bridge or service cannot read the screen.
{
	my @spoken;
	no warnings 'redefine';
	local *subs::say_it = sub { push @spoken, $_[0]; return 1; };
	local *subs::accessibility_bridge_call = sub {
		my ($method) = @_;
		return { ok => 1, result => { found => 0 } } if $method eq 'accessibility.snapshot';
		return { ok => 1, result => { service_connected => Mojo::JSON::false(), text => '' } }
			if $method eq 'accessibility.probe';
		return { ok => 0 };
	};
	my $off = subs::accessibility_read_aloud({ text => '', bridge => 1 });
	is($off->{'ok'}, 0, 'a disconnected accessibility service is refused');
	like($off->{'error'}, qr/not connected/i, 'the error explains the service is not connected');
	is(scalar @spoken, 0, 'nothing is spoken while disconnected');

	local *subs::accessibility_bridge_call = sub {
		my ($method) = @_;
		return { ok => 1, result => { found => 0 } } if $method eq 'accessibility.snapshot';
		return { ok => 1, result => { service_connected => Mojo::JSON::true(), error => 'no_active_window', text => '' } }
			if $method eq 'accessibility.probe';
		return { ok => 0 };
	};
	my $nowin = subs::accessibility_read_aloud({ text => '', bridge => 1 });
	is($nowin->{'ok'}, 0, 'no active window is refused');
	like($nowin->{'error'}, qr/no active window/i, 'the error names the missing active window');

	local *subs::accessibility_bridge_call = sub {
		my ($method) = @_;
		return { ok => 1, result => { found => 0 } } if $method eq 'accessibility.snapshot';
		return { ok => 1, result => { service_connected => Mojo::JSON::true(), text => '', error => '' } }
			if $method eq 'accessibility.probe';
		return { ok => 0 };
	};
	my $empty = subs::accessibility_read_aloud({ text => '', bridge => 1 });
	is($empty->{'ok'}, 0, 'empty screen text is refused');
	like($empty->{'error'}, qr/no selected text or screen text/i, 'the error says there is nothing to read');

	local *subs::accessibility_bridge_call = sub { return { ok => 0, error => 'did not answer' } };
	my $down = subs::accessibility_read_aloud({ text => '', bridge => 1 });
	is($down->{'ok'}, 0, 'a bridge that does not answer is refused');
	like($down->{'error'}, qr/did not answer/i, 'the error says the bridge did not answer');
	is(scalar @spoken, 0, 'nothing is spoken when every read fails');
}

# --- controller actions -------------------------------------------------------
{
	package AssistCtl;
	sub new {
		my ($class, %params) = @_;
		return bless { params => { %params }, json => undef, rendered => undef }, $class;
	}
	sub param {
		my ($self, $k, $v) = @_;
		$self->{'params'}->{$k} = $v if @_ > 2;
		return $self->{'params'}->{$k};
	}
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'} if exists $args{'json'};
		$self->{'render_args'} = \%args;
		return 1;
	}
	sub rendered { my ($self, $status) = @_; $self->{'rendered'} = $status; return $status; }
	package AssistRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

# Save stores both the accessibility config (read_aloud) and assistive display.
{
	my (@writes, %blob);
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $blob{ $a->{'setting'} } if ($a->{'app'} // '') eq '__president' && $a->{'setting'} eq 'accessibility';
		return undef;
	};
	local *subs::setting_setter = sub {
		my ($a) = @_;
		push @writes, $a;
		$blob{ $a->{'setting'} } = $a->{'value'} if $a->{'app'} eq '__president' && $a->{'setting'} eq 'accessibility';
		return 1;
	};
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::log_writer           = sub { return 1 };
	local *subs::misc_setting         = sub { return undef };
	local *subs::rightNow             = sub { return 1_800_000_000_000 };
	my $c = AssistCtl->new(
		device => $sig_a,
		config => encode_json({ enabled => 1, read_aloud => 1 }),
		assist => encode_json({ text_size => 'large', contrast => 'high', reduced_motion => 'on' }),
	);
	Manager::action_19442($c);
	is($c->{'json'}->{'ok'}, 1, 'the save action stores config and assistive display together');
	is($c->{'json'}->{'saved'}->{'read_aloud'} ? 1 : 0, 1, 'read_aloud is in the saved config');
	is($c->{'json'}->{'assist'}->{'text_size'}, 'large', 'the saved assistive display is returned');
	my @assist_writes = grep { ($_->{'app'} // '') eq 'misc' } @writes;
	is(scalar @assist_writes, 3, 'three misc settings are written for the assistive display');
	my %by_setting = map { $_->{'setting'} => $_->{'value'} } @assist_writes;
	is($by_setting{'assist_text_size'}, 'large', 'text size is written');
	is($by_setting{'assist_contrast'}, 'high', 'contrast is written');
	is($by_setting{'assist_reduced_motion'}, 'on', 'reduced motion is written');
	is($assist_writes[0]->{'device'}, $sig_a, 'the assistive display is stored on the target machine row');
}

# Read aloud route refuses when the opt-in is off, then speaks explicit text.
{
	my @spoken;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::accessibility_for    = sub { return { read_aloud => Mojo::JSON::false() } };
	local *subs::say_it               = sub { push @spoken, $_[0]; return 1; };
	local *subs::log_writer           = sub { return 1 };
	my $c = AssistCtl->new(device => $sig_a, text => 'Hello there');
	Manager::action_19446($c);
	is($c->{'json'}->{'ok'}, 0, 'read aloud is refused while the opt-in is off');
	like($c->{'json'}->{'error'}, qr/Turn Read aloud on/i, 'the error tells the person to turn it on and save');
	is(scalar @spoken, 0, 'nothing is spoken while the opt-in is off');

	local *subs::accessibility_for = sub { return { read_aloud => Mojo::JSON::true() } };
	my $c2 = AssistCtl->new(device => $sig_a, text => ' Hello there ');
	Manager::action_19446($c2);
	is($c2->{'json'}->{'ok'}, 1, 'explicit text is read aloud once the opt-in is on');
	is($c2->{'json'}->{'source'}, 'selection', 'explicit text reports the selection source');
	is_deeply(\@spoken, ['Hello there'], 'the house voice receives the selected text');
}

# On the phone, the route asks the bridge for the current screen when no text is supplied.
{
	my (@spoken, @methods);
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'mobile' };
	local *subs::accessibility_for    = sub { return { read_aloud => Mojo::JSON::true() } };
	local *subs::say_it               = sub { push @spoken, $_[0]; return 1; };
	local *subs::log_writer           = sub { return 1 };
	local *subs::device_call          = sub {
		my ($method) = @_;
		push @methods, $method;
		return { found => 0 } if $method eq 'accessibility.snapshot';
		return { service_connected => Mojo::JSON::true(), text => 'the screen says hello', error => '' }
			if $method eq 'accessibility.probe';
		return undef;
	};
	my $c = AssistCtl->new(device => $sig_a, text => '');
	Manager::action_19446($c);
	is($c->{'json'}->{'ok'}, 1, 'the phone route reads the current screen aloud');
	is($c->{'json'}->{'source'}, 'screen', 'the result reports the screen source');
	is_deeply(\@spoken, ['the screen says hello'], 'the bridge screen text is spoken');
	is_deeply(\@methods, ['accessibility.snapshot', 'accessibility.probe'], 'selection snapshot is tried before the current screen');
}

# A read aloud request for another machine is relayed over the signed rail.
{
	my @relay;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return bless { rows => [ { signatorial => $where->{'signatorial'}, uuid => 'peer-uuid', device => 'mobile' } ] }, 'AssistRows';
	};
	local *subs::remote_relay_request = sub {
		my ($c, $extra) = @_;
		push @relay, $extra;
		return '{"ok":1,"source":"selection"}';
	};
	my $c = AssistCtl->new(device => $sig_b, text => 'remote words');
	Manager::action_19446($c);
	is($c->{'json'}->{'ok'}, 1, 'a peer read aloud returns the relayed answer');
	is($relay[0]->{'url'}, '/manager/configure/accessibility/read_aloud', 'the relay names the read aloud route');
	is($relay[0]->{'params'}->{'device'}, $sig_b, 'the relay names the target machine');
	is($relay[0]->{'params'}->{'text'}, 'remote words', 'the selected text is relayed');
}

# --- routes, template, JS, layout, CSS and help ------------------------------
{
	require "$root/lib/JawnOS/Routes/manager_configure4.pm";
	my %routes = map { $_->[2] => [ $_->[1], $_->[3] ] } JawnOS::Routes::manager_configure4->routes;
	is_deeply($routes{'/manager/configure/accessibility/read_aloud'}, [ 'post', 'action_19446' ], 'the read aloud route is registered');
}
my $tmpl = read_file("$root/templates/configure/accessibility_list.html.ep");
like($tmpl, qr/class="accessibility_read_aloud"/, 'the template has the Read aloud opt-in');
like($tmpl, qr/class="accessibility_assist_text_size"/, 'the template has the assistive text size control');
like($tmpl, qr/class="accessibility_assist_contrast"/, 'the template has the assistive contrast control');
like($tmpl, qr/class="accessibility_assist_reduced_motion"/, 'the template has the reduced motion control');
like($tmpl, qr/class="accessibility_read_aloud_play"/, 'the template has the Read aloud button');
like($tmpl, qr/class="accessibility_read_aloud_text"/, 'the template has the optional selected text field');
like($tmpl, qr/aria-label="[^"]*Read aloud/, 'the Read aloud controls carry accessible labels');

my $js = read_file("$root/public/js/manager/configure/17_accessibility.js");
like($js, qr#/manager/configure/accessibility/read_aloud#, 'the JS posts read aloud requests');
like($js, qr/function accessibilityAssistGather/, 'the JS gathers assistive display controls');
like($js, qr/function accessibilityAssistPaint/, 'the JS paints assistive display attributes live');
like($js, qr/read_aloud: view\.find\('\.accessibility_read_aloud'\)/, 'the JS gathers the Read aloud opt-in');
like($js, qr/jawnosT/, 'the JS labels are translatable through jawnosT');

my $layout = read_file("$root/templates/layouts/manager.html.ep");
like($layout, qr/data-assist-text=/, 'the Manager layout exposes the text size attribute');
like($layout, qr/data-assist-contrast=/, 'the Manager layout exposes the contrast attribute');
like($layout, qr/data-assist-motion=/, 'the Manager layout exposes the reduced motion attribute');

my $css = read_file("$root/public/css/manager.css");
like($css, qr/body\[data-assist-text="large"\]/, 'the Manager CSS has the large text preset');
like($css, qr/body\[data-assist-text="larger"\]/, 'the Manager CSS has the larger text preset');
like($css, qr/body\[data-assist-contrast="high"\]/, 'the Manager CSS has high contrast overrides');
like($css, qr/body\[data-assist-motion="on"\]/, 'the Manager CSS has the reduced motion override');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/accessibility_read_aloud/, 'the domain loader exposes the read aloud helper');
like($loader, qr/accessibility_assist_apply/, 'the domain loader exposes the assistive display helper');

require "$root/perl/help.pl";
my $topic = help::get('configure');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/Read aloud/, 'the Configure help topic explains Read aloud');
like($body, qr/Assistive display/, 'the Configure help topic explains Assistive display');
like($body, qr/Text size/, 'the Configure help topic names Text size');
like($body, qr/Reduce motion/, 'the Configure help topic names Reduce motion');
like($body, qr/never written to the log/, 'the Configure help topic says screen text is not logged');

done_testing();
