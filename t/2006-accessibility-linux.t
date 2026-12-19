# tests-for: scripts/accessibility_linux.pl lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_configure4.pm templates/configure/accessibility_list.html.ep public/js/manager/configure/17_accessibility.js lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Part21.pm perl/help/topics_configure.pl
# covers:    the Linux AT-SPI2 accessibility reader script (tree flattening,
#            caps, privacy skips, fixture/selftest, clear dependency errors) and
#            the house helpers/status/probe/template/help that expose it.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir tempfile);
use JSON::PP ();
use JawnOSTest;

my $root = root();
my $script = "$root/scripts/accessibility_linux.pl";
my $dir = tempdir(CLEANUP => 1);

sub write_json_file {
	my ($name, $data) = @_;
	my $path = "$dir/$name";
	open my $fh, '>:encoding(UTF-8)', $path or die "write $path: $!";
	print {$fh} JSON::PP->new->utf8->canonical->encode($data);
	close $fh;
	return $path;
}

sub run_script {
	my (@args) = @_;
	my $pid = open(my $fh, '-|', $^X, $script, @args);
	die "could not run test script: $!" unless defined $pid;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	my $rc = $? >> 8;
	my $json = eval { JSON::PP::decode_json($out) };
	return ($rc, $json, $out);
}

# --- script selftest and fixture paths --------------------------------------
{
	my ($rc, $json) = run_script('--selftest');
	is($rc, 0, 'the script selftest exits cleanly');
	ok(ref $json eq 'HASH' && $json->{'ok'}, 'the selftest reports ok');
	ok(($json->{'checks'} || 0) >= 10, 'the selftest ran its tree checks');
	is_deeply($json->{'failed'}, [], 'no selftest checks failed');
}

my $fixture = write_json_file('tree.json', {
	app        => 'ca.libro',
	package    => 'ca.libro',
	window_title => 'Libro',
	service_connected => 1,
	tree => {
		role => 'frame', name => 'Libro', visible => 1, children => [
			{ role => 'label', name => 'Account', visible => 1 },
			{ role => 'label', name => 'Account', visible => 1 },
			{ role => 'label', name => 'Hidden', visible => 0 },
			{ role => 'password text', name => 'hunter2', visible => 1 },
			{ role => 'entry', name => 'PIN', text => '9999', visible => 1 },
			{ role => 'text', text => "Chequing\nSavings", visible => 1 },
		],
	},
});
{
	my ($rc, $json) = run_script('--probe', '--fixture', $fixture,
		'--config-json', '{"enabled":true,"redact_fields":["PIN"]}');
	is($rc, 0, 'fixture probe exits cleanly');
	ok($json->{'ok'}, 'fixture probe reports ok');
	is($json->{'service_connected'}, 1, 'fixture probe reports service_connected');
	is($json->{'package'}, 'ca.libro', 'fixture probe returns the package');
	is($json->{'window_title'}, 'Libro', 'fixture probe returns the window title');
	is($json->{'line_count'}, 4, 'fixture probe counts the flattened unique lines');
	is($json->{'text'}, "Libro\nAccount\nChequing\nSavings", 'fixture probe flattens visible text, deduped and redacted');
	unlike($json->{'text'}, qr/hunter2|Hidden|9999/, 'password, hidden and redacted values are not in the text');
}

# ---- node ids and bounds for the Guide's screen actions ---------------------
my $nodes_fixture = write_json_file('nodes.json', {
	app => 'Chromium', package => 'chromium', window_title => 'Facebook',
	service_connected => 1,
	tree => {
		role => 'frame', name => 'Facebook', visible => 1, extents => [0, 0, 1280, 800], children => [
			{ role => 'image', name => 'Picture from Joe', visible => 1, extents => [100, 200, 200, 200] },
			{ role => 'push button', name => 'Like', visible => 1, extents => [20, 40, 80, 30] },
			{ role => 'label', name => 'Hidden', visible => 0, extents => [1, 1, 50, 20] },
			{ role => 'password text', name => 'secret', visible => 1, extents => [10, 10, 100, 20] },
		],
	},
});
{
	my ($rc, $json) = run_script('--probe', '--fixture', $nodes_fixture, '--config-json', '{"enabled":true}');
	is($rc, 0, 'probe with node bounds exits cleanly');
	ok($json->{'ok'}, 'probe with node bounds reports ok');
	is_deeply($json->{'window_bounds'}, [ 0, 0, 1280, 800 ], 'the focused window bounds are returned');
	my $nodes = ref $json->{'nodes'} eq 'ARRAY' ? $json->{'nodes'} : [];
	ok(scalar(@{$nodes}) >= 2, 'the visible nodes are listed');
	my ($picture) = grep { ($_->{'name'} // '') eq 'Picture from Joe' } @{$nodes};
	ok($picture, 'a named image node is listed');
	like($picture->{'id'} // '', qr/^d[0-9a-f]{8}$/, 'with a stable node id');
	is($picture->{'left'}, 100, 'and its left bound');
	is($picture->{'right'}, 300, 'and its right bound');
	my @names = map { $_->{'name'} // '' } @{$nodes};
	ok(!(grep { $_ eq 'Hidden' } @names), 'a hidden node is not listed');
	ok(!(grep { $_ eq 'secret' } @names), 'a secure field is not listed');
}

{
	my ($rc, $json) = run_script('--probe', '--fixture', $fixture,
		'--config-json', '{"paused":true}');
	ok($rc == 0 && $json->{'ok'} && $json->{'paused'}, 'paused config returns a paused result');
	is($json->{'text'}, '', 'paused config emits no screen text');
	is($json->{'line_count'}, 0, 'paused config has no lines');
}

{
	my ($rc, $json) = run_script('--probe', '--fixture', $fixture,
		'--config-json', '{"blocked_packages":["ca.libro"]}');
	ok($rc == 0 && $json->{'ok'} && $json->{'blocked'}, 'a blocked package returns a blocked result');
	is($json->{'text'}, '', 'a blocked package emits no screen text');
}

{
	my ($rc, $json) = run_script('--probe', '--fixture', $fixture,
		'--config-json', '{"enabled":false}');
	ok($rc == 0 && $json->{'ok'} && $json->{'disabled'}, 'disabled config returns a disabled result');
	is($json->{'text'}, '', 'disabled config emits no screen text');
}

# --- active window and browser URL ------------------------------------------
my $browser_fixture = write_json_file('browser.json', {
	app          => 'Firefox',
	package      => 'firefox',
	window_title => 'Example - Firefox',
	service_connected => 1,
	tree => {
		role => 'frame', name => 'Example - Firefox', visible => 1, children => [
			{ role => 'entry', name => 'Search with Google or enter address',
			  text => 'https://example.com/checkout', visible => 1 },
			{ role => 'document web', name => 'Example', visible => 1 },
		],
	},
});
{
	my ($rc, $json) = run_script('--active', '--fixture', $browser_fixture,
		'--config-json', '{"enabled":true}');
	ok($rc == 0 && $json->{'ok'}, 'active mode exits cleanly');
	is($json->{'app'}, 'Firefox', 'active mode names the focused app');
	is($json->{'window_title'}, 'Example - Firefox', 'active mode carries the window title');
	is($json->{'browser'}, 1, 'active mode marks a browser');
	is($json->{'url'}, 'https://example.com/checkout', 'active mode reads the address bar');
	is($json->{'url_source'}, 'address_bar', 'active mode says where the URL came from');
}
{
	my ($rc, $json) = run_script('--active', '--fixture', $browser_fixture,
		'--config-json', '{"enabled":true,"paused":true}');
	ok($rc == 0 && $json->{'ok'} && $json->{'paused'}, 'active mode honours the paused switch');
	is($json->{'url'}, '', 'a paused machine emits no URL');
}
{
	my ($rc, $json) = run_script('--active', '--fixture', $browser_fixture,
		'--config-json', '{"enabled":true,"blocked_packages":["firefox"]}');
	ok($rc == 0 && $json->{'ok'} && $json->{'blocked'}, 'active mode honours a blocked browser');
	is($json->{'url'}, '', 'a blocked browser emits no URL');
}
{
	my ($rc, $json) = run_script('--active', '--fixture', $browser_fixture,
		'--config-json', '{"enabled":true,"redact_fields":["address"]}');
	ok($rc == 0 && $json->{'ok'}, 'active mode redacts a matching field');
	is($json->{'url'}, '', 'a redacted address bar emits no URL');
}
{
	my ($rc, $json) = run_script('--active', '--fixture', $fixture,
		'--config-json', '{"enabled":true}');
	ok($rc == 0 && $json->{'ok'}, 'active mode reads a non-browser window');
	is($json->{'browser'}, 0, 'a non-browser app is not a browser');
	is($json->{'url'}, '', 'a non-browser app emits no URL');
}

{
	my $config = write_json_file('config.json', {
		enabled => 1,
		apps => [ { package => 'ca.libro', label => 'Libro', mode => 'ledger' } ],
	});
	my ($rc, $json) = run_script('--snapshot', '--fixture', $fixture, '--config', $config);
	ok($rc == 0 && $json->{'ok'}, 'snapshot with a configured tracked app succeeds');
	is($json->{'mode'}, 'ledger', 'snapshot reports the configured mode');
	is($json->{'package'}, 'ca.libro', 'snapshot reports the tracked package');
	ok(defined $json->{'at'} && $json->{'at'} > 0, 'snapshot carries a timestamp');
}

{
	my ($rc, $json) = run_script('--snapshot', '--fixture', $fixture,
		'--config-json', '{"apps":[]}');
	is($rc, 0, 'snapshot with no tracked apps exits cleanly');
	is($json->{'ok'}, 0, 'snapshot with no tracked apps reports failure');
	like($json->{'error'}, qr/No tracked app is configured/, 'with a clear configuration error');
}

{
	my ($rc, $json) = run_script('--probe', '--fixture', "$dir/missing.json");
	is($rc, 0, 'a missing fixture exits cleanly');
	is($json->{'ok'}, 0, 'a missing fixture reports failure');
	like($json->{'error'}, qr/fixture could not be read/, 'with a clear fixture error');
}

{
	require IPC::Open3;
	require Symbol;
	my $err = Symbol::gensym();
	my ($in, $out);
	my $pid = IPC::Open3::open3($in, $out, $err, $^X, $script, '--probe', '--fixture', $fixture, '--config', '-');
	print {$in} '{"paused":true}';
	close $in;
	local $/;
	my $raw = <$out> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $rc = $? >> 8;
	my $json = eval { JSON::PP::decode_json($raw) };
	ok($rc == 0 && $json && $json->{'paused'}, 'config JSON can be read from stdin');
}

# The desktop companion asks for control/text bounds (geometry and role only).
{
	my ($rc, $json) = run_script('--obstacles', '--config-json', '{"enabled":false}');
	is($rc, 0, 'obstacles mode exits cleanly');
	ok($json->{'ok'}, 'disabled obstacles reports ok');
	is($json->{'disabled'}, 1, 'disabled obstacles says so');
	is_deeply($json->{'obstacles'}, [], 'and returns no boxes');
}
{
	my ($rc, $json) = run_script('--obstacles', '--config-json', '{"paused":true}');
	is($rc, 0, 'paused obstacles exits cleanly');
	ok($json->{'paused'}, 'paused obstacles says so');
	is_deeply($json->{'obstacles'}, [], 'and returns no boxes');
}
{
	my $helper = read_file($script);
	like($helper, qr/--obstacles/, 'the helper documents the obstacle mode');
	like($helper, qr/sub perform_obstacles/, 'with one obstacle reader entry point');
	like($helper, qr/sub gdbus_obstacles/, 'and a gdbus fallback when the Atspi typelib is absent');
	like($helper, qr/org\.a11y\.atspi\.Component\.GetExtents/, 'that asks only for element bounds');
		like($helper, qr/page tab list/, 'browser tab strips are clickable controls');
		like($helper, qr/column header/, 'and sortable column headers too');
		like($helper, qr/jawnos.*browse|browse.*jawnos/s, 'JawnOS Browse keeps its controls in the obstacle list');
}

# Missing tools/bus degrade to a clear JSON error instead of a crash.
{
	local $ENV{'PATH'} = '/nonexistent';
	my ($rc, $json) = run_script('--status', '--timeout', '1');
	is($rc, 0, 'status with no helper tools exits cleanly');
	ok(ref $json eq 'HASH', 'status with no helper tools still prints JSON');
	is($json->{'ok'}, 0, 'status with no helper tools reports failure');
	is($json->{'service_connected'}, 0, 'status with no helper tools reports not connected');
	ok(length($json->{'error'} || ''), 'status with no helper tools gives a readable error');
}

# --- reading the machine config from the house settings blob ----------------
{
	my $db_path = "$dir/test.db";
	my $dbh = eval { require DBI; DBI->connect("dbi:SQLite:dbname=$db_path", '', '', { RaiseError => 1, AutoCommit => 1 }) };
	if ($dbh) {
		$dbh->do("create table settings (setting varchar(50), value text, timestamp varchar(25), server_time varchar(500), app varchar(50), device varchar(255))");
		my $sig = 'a' x 32;
		my $blob = JSON::PP->new->utf8->canonical->encode({
			$sig => {
				enabled => JSON::PP::true,
				apps => [ { package => 'org.example.notes', label => 'Notes', mode => 'transcript' } ],
			},
		});
		my $st = $dbh->prepare("insert into settings (setting, value, timestamp, server_time, app, device) values ('accessibility', ?, '1', '1', '__president', ?)");
		$st->execute($blob, $sig);
		$dbh->disconnect;
		my ($rc, $json) = run_script('--snapshot', '--db', $db_path, '--device', $sig, '--fixture', $fixture);
		ok($rc == 0 && $json->{'ok'}, 'snapshot reads this machine config from the house blob');
		is($json->{'package'}, 'org.example.notes', 'the tracked app package comes from the blob keyed by signatorial');
		is($json->{'mode'}, 'transcript', 'the tracked app mode comes from the blob');
	}
	else {
		skip('DBD::SQLite is not available', 3);
	}
}

# --- house helpers: capture, run, status, probe -----------------------------
require "$root/lib/JawnOS/Domain/Accessibility.pm";
require "$root/lib/JawnOS/Controller/manager_configure4.pm";
subs::preload($_) for qw(rightNow subprocessor device_call remote_relay_request db_select peer_verify peer_allows setting_grabber setting_setter signatorial_designer device_setter log_writer relay_fresh);

{
	ok(subs::accessibility_linux_supported() ? 1 : 0, 'this test host is Linux');
	my $argv = subs::accessibility_linux_argv({ mode => 'probe', package => 'ca.libro', timeout => 4 });
	is($argv->[0], $^X, 'the helper argv starts with the perl interpreter');
	like($argv->[1], qr{scripts/accessibility_linux\.pl$}, 'and names the helper script');
	ok((grep { $_ eq '--probe' } @{$argv}), 'probe mode passes --probe');
	ok((grep { $_ eq 'ca.libro' } @{$argv}), 'and the package argument');
}

{
	my $cap = subs::accessibility_linux_capture([ $^X, '-e', 'print "x" x 5000' ], 2, 100);
	ok($cap->{'ok'} && $cap->{'truncated'}, 'capture caps a helper that writes too much');
	ok(length($cap->{'stdout'}) <= 100, 'captured stdout stays within the byte cap');
	my $slow = subs::accessibility_linux_capture([ $^X, '-e', 'sleep 5' ], 0.3, 100);
	ok($slow->{'ok'} && $slow->{'timed_out'}, 'capture kills a helper that runs past its timeout');
}

{
	my @captured;
	no warnings 'redefine';
	local *subs::accessibility_linux_capture = sub {
		my ($argv, $timeout, $max_bytes) = @_;
		push @captured, [ $argv, $timeout, $max_bytes ];
		return { ok => 1, stdout => '{"ok":1,"service_connected":1,"dependency":"python3-gi/Atspi"}' };
	};
	my $status = subs::accessibility_linux_status({ device => 'a' x 32, timeout => 2 });
	ok($status->{'ok'} && $status->{'service_connected'}, 'status helper decodes the script JSON');
	is($status->{'dependency'}, 'python3-gi/Atspi', 'status helper keeps the dependency detail');
	ok((grep { $_ eq '--status' } @{ $captured[0]->[0] }), 'status helper runs the script status mode');
}

{
	no warnings 'redefine';
	local *subs::accessibility_linux_capture = sub { return { ok => 1, stdout => '{"ok":1,"service_connected":1,"package":"ca.libro","app":"ca.libro","window_title":"Libro","line_count":1,"text":"hi"}' } };
	my $probe = subs::accessibility_linux_probe({ package => 'ca.libro', device => 'a' x 32 });
	ok($probe->{'ok'} && $probe->{'service_connected'}, 'probe helper returns the script probe JSON');
	is($probe->{'text'}, 'hi', 'probe helper keeps the flattened text');

	local *subs::accessibility_linux_capture = sub { return { ok => 0, error => 'could not start helper' } };
	my $failed = subs::accessibility_linux_probe({});
	is($failed->{'ok'}, 0, 'a helper that cannot start becomes ok 0');
	like($failed->{'error'}, qr/could not start/, 'with the start error');

	local *subs::accessibility_linux_capture = sub { return { ok => 1, timed_out => 1, stdout => '' } };
	$failed = subs::accessibility_linux_probe({});
	like($failed->{'error'}, qr/timed out/, 'a timed-out helper becomes a clear timeout error');

	local *subs::accessibility_linux_capture = sub { return { ok => 1, stdout => 'not json' } };
	$failed = subs::accessibility_linux_probe({});
	like($failed->{'error'}, qr/invalid JSON/, 'invalid helper output becomes a clear JSON error');
}

# --- controller and template wiring -----------------------------------------
{
	package AccessCtl;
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
	sub rendered { my ($self, $status) = @_; $self->{'rendered'} = $status; return $status }
	package AccessCtlRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
}

{
	my $sig = 'a' x 32;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::accessibility_linux_supported = sub { return 1 };
	local *subs::accessibility_linux_status = sub {
		my ($args) = @_;
		return { ok => 0, supported => 1, available => 1, service_connected => 0, dependency => 'gdbus', error => 'no bus' };
	};
	my $c = AccessCtl->new();
	Manager::action_19441($c);
	is($c->{'render_args'}->{'linux_supported'}, 1, 'the panel receives Linux support status');
	is($c->{'render_args'}->{'linux_status'}->{'dependency'}, 'gdbus', 'and the Linux service status');
}

{
	my $sig = 'a' x 32;
	my @calls;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::accessibility_linux_supported = sub { return 1 };
	local *subs::accessibility_linux_probe = sub {
		my ($args) = @_;
		push @calls, $args;
		return { ok => 0, service_connected => 0, error => 'AT-SPI2 accessibility bus is not available' };
	};
	my $c = AccessCtl->new(device => $sig, package => '');
	Manager::action_19444($c);
	is($c->{'json'}->{'ok'}, 0, 'a failed Linux probe answers ok 0');
	like($c->{'json'}->{'error'}, qr/AT-SPI2/, 'with the clear Linux error');
	ok(ref $c->{'json'}->{'probe'} eq 'HASH', 'and includes the Linux probe detail');
}

{
	my $sig_a = 'a' x 32;
	my $sig_b = 'b' x 32;
	my @relay;
	no warnings 'redefine';
	local *subs::signatorial_designer = sub { return $sig_a };
	local *subs::device_setter        = sub { return 'computer' };
	local *subs::db_select = sub {
		my ($table, $cols, $where) = @_;
		return bless { rows => [ { signatorial => $where->{'signatorial'}, uuid => 'peer-uuid', device => 'computer' } ] }, 'AccessCtlRows';
	};
	local *subs::remote_relay_request = sub {
		my ($c, $extra) = @_;
		push @relay, $extra;
		return '{"ok":1,"probe":{"text":"desktop tree"}}';
	};
	my $c = AccessCtl->new(device => $sig_b, package => 'org.example.notes');
	Manager::action_19444($c);
	ok($c->{'json'}->{'ok'}, 'a peer Linux computer probe is relayed instead of refused');
	is($c->{'json'}->{'probe'}->{'text'}, 'desktop tree', 'with the peer probe payload');
	is(scalar @relay, 1, 'the relay ran once');
	is($relay[0]->{'params'}->{'device'}, $sig_b, 'naming the desktop peer');
}

{
	my $template = read_file("$root/templates/configure/accessibility_list.html.ep");
	like($template, qr/accessibility_linux_status/, 'the template renders the Linux accessibility service status');
	like($template, qr/Linux accessibility service:/, 'with a translatable Linux status label');
	unlike($template, qr/not built yet \(Linux later\)/, 'the old not-built note is gone');
	like($template, qr/\$linux_supported_flag/, 'the Linux probe card follows Linux support');
	my $js = read_file("$root/public/js/manager/configure/17_accessibility.js");
	like($js, qr/accessibility_linux\.pl/, 'the JS documents the Linux helper');
}

{
	require "$root/perl/help.pl";
	my $topic = help::get('configure');
	my $body = join ' ', @{ $topic->{'body'} || [] };
	like($body, qr/Linux accessibility service/, 'the Configure help topic explains the Linux service');
	like($body, qr/AT-SPI2/, 'mentions the desktop accessibility bus');
	like($body, qr/scripts\/accessibility_linux\.pl/, 'names the Linux helper script');
	like($body, qr/focused window/, 'says how Linux differs from Android');
	my $steps = join ' ', @{ $topic->{'steps'} || [] };
	like($steps, qr/Linux desktop/, 'the steps mention probing from a Linux desktop');
}

done_testing();
