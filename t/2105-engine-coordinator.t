# tests-for: engine/crates/jawn-ui/src/coordinator.rs engine/crates/jawn-ui/examples/coordinator.rs engine/crates/jawn-ui/src/lib.rs engine/crates/jawn-ui/Cargo.toml scripts/engine_coordinator_bridge.pl docs/compositor-backed-engine.md
# covers:    the engine-spine native coordinator screen: parsing the compositor
#            list line into a CoordinatorScreen, building the coordinator bar
#            UiState/actions, the runnable Wayland example with a live bridge,
#            and the compositor-IPC/one-line-protocol bridge script.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $crate = "$root/engine/crates/jawn-ui";
my $coord = read_file("$crate/src/coordinator.rs");
my $example = read_file("$crate/examples/coordinator.rs");
my $lib = read_file("$crate/src/lib.rs");
my $toml = read_file("$crate/Cargo.toml");
my $bridge = read_file("$root/scripts/engine_coordinator_bridge.pl");
my $python = $ENV{'PYTHON'} || 'python3';

like($coord, qr/^pub struct CoordinatorRow\b/m, 'the coordinator model has a row type');
like($coord, qr/^pub struct CoordinatorScreen\b/m, 'and a screen state');
like($coord, qr/fn from_list_line\(/, 'it parses one compositor list line');
like($coord, qr/fn visible_rows\(/, 'filters visible active-desk rows');
like($coord, qr/fn to_state\(/, 'and builds a coordinator bar UiState');
like($coord, qr/window\.focus:page:/, 'with page-window focus actions');
like($coord, qr/window\.focus:native:/, 'and native-window focus actions');
like($coord, qr/coordinator\.cycle:/, 'and cycle actions');
like($coord, qr/coordinator\.refresh/, 'and a refresh action');
like($coord, qr/#\[test\]/, 'with pure unit tests');

like($example, qr/WaylandHost::open_with_app_id\(/, 'the coordinator example opens a Wayland host');
like($example, qr/--bridge-command/, 'and supports a live bridge command');
like($example, qr/pump_with_fd\(/, 'with idle waits on the bridge pipe');
like($example, qr/engine_coordinator_bridge\.pl --once/, 'defaulting to the bridge state command');
like($example, qr/take_actions\(\)/, 'and forwards host actions to the bridge');
like($lib, qr/mod coordinator;/, 'lib.rs exposes the coordinator module');
like($lib, qr/pub use coordinator::\{CoordinatorRow, CoordinatorScreen\}/,
	'and re-exports its types');
like($toml, qr/name = "coordinator"[\s\S]*required-features = \["wayland"\]/,
	'Cargo.toml registers the wayland-gated example');

like($bridge, qr/engine_coordinator_bridge\.pl/, 'the bridge script names itself');
like($bridge, qr/--state-command/, 'it supports a fixture state command');
like($bridge, qr/page-focus/, 'page-window focus maps to page-focus');
like($bridge, qr/'focus'/, 'native focus maps to focus');
like($bridge, qr/'desk'/, 'desk changes map to desk');
like($bridge, qr/coordinator.*cycle:/, 'and cycle actions map to cycle');

subtest 'cargo coordinator tests pass' => sub {
	my $cargo = $ENV{'CARGO'} || '';
	if (!length $cargo) {
		my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
		$cargo = $on_path ? 'cargo' : (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
	}
	plan skip_all => 'no cargo toolchain on this machine' unless length $cargo;
	my $target = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target;
	my $out = `'$cargo' test --offline --manifest-path '$root/engine/Cargo.toml' -p jawn-ui coordinator 2>&1`;
	is($? >> 8, 0, 'cargo test coordinator tests pass') or diag($out);
	like($out, qr/coordinator::tests::parses_native_and_page_rows_and_filters_visible/,
		'the parser/visibility test ran');
};

subtest 'bridge --once and fake compositor socket' => sub {
	my $out = `cd '$root' && perl scripts/engine_coordinator_bridge.pl --once --state-command 'printf %s "{\\"ok\\":true,\\"active_desk\\":1,\\"usable\\":[0,0,800,600],\\"windows\\":[]}"' 2>&1`;
	is($? >> 8, 0, '--once exits 0 with a state line') or diag($out);
	like($out, qr/"active_desk":1/, 'and emits the list JSON');

	my $dir = tempdir(CLEANUP => 1);
	my $sock = "$dir/comp.sock";
	my $record = "$dir/commands.txt";
	my $pid = fork();
	plan skip_all => 'fork unavailable' unless defined $pid;
	if ($pid == 0) {
		require IO::Socket::UNIX;
		my $server = IO::Socket::UNIX->new(
			Type => IO::Socket::UNIX::SOCK_STREAM(),
			Local => $sock, Listen => 5) or exit 2;
		open(my $fh, '>', $record) or exit 2;
		for my $n (1 .. 2) {
			my $client = $server->accept() or last;
			$client->autoflush(1);
			my $line = <$client>;
			last unless defined $line;
			chomp $line;
			print $fh "$line\n";
			if ($n == 1) {
				print $client '{"ok":true,"active_desk":1,"usable":[0,0,800,600],"windows":[{"kind":"page","id":"window_10","app":"mail","title":"Inbox","x":0,"y":0,"w":300,"h":200,"visible":true,"focused":false,"desk":1,"stack":2}]}';
				print $client "\n";
			} else {
				print $client '{"ok":true,"page_window":"window_10"}', "\n";
			}
			close $client;
		}
		close $fh;
		exit 0;
	}
	for (1 .. 30) { last if -S $sock; select undef, undef, undef, 0.05; }
	ok(-S $sock, 'fake compositor socket came up') or diag('no socket');
	my $action = "$dir/action.json";
	open(my $afh, '>', $action) or die $!;
	print $afh '{"type":"action","revision":1,"kind":"press","target":"click","value":"window.focus:page:window_10"}', "\n";
	close $afh;
	my $run = `cd '$root' && perl scripts/engine_coordinator_bridge.pl --socket '$sock' < '$action' 2>&1`;
	is($? >> 8, 0, 'bridge exited cleanly on stdin EOF') or diag($run);
	like($run, qr/"id":"window_10"/, 'the bridge emitted the compositor row');
	waitpid($pid, 0);
	my $seen = -e $record ? read_file($record) : '';
	like($seen, qr/^list$/m, 'the bridge requested list');
	like($seen, qr/^page-focus window_10$/m, 'and sent page-focus for the activation');
};

done_testing();
