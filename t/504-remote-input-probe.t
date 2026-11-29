# tests-for: scripts/remote_input_probe.pl public/js/manager/remote_input/01_remote_control_iife.js templates/apps/network.html.ep lib/JawnOS/Manager/Part28.pm lib/JawnOS/Controller/manager_misc11.pm perl/help/topics_web.pl
# covers:    The Remote Machines accordion can trace input. The browser adds a
#            trace event to each batch, the target stamps receive/apply, the
#            sender stamps send/ack, and scripts/remote_input_probe.pl reads the
#            log. A relative step is scaled by the two screens' ratio so a
#            swipe across this screen crosses the target screen too.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(decode_json);

my $root = "$FindBin::Bin/..";
sub source { my ($path) = @_; return read_file("$root/$path"); }

my $tpl   = source('templates/apps/network.html.ep');
my $js    = source('public/js/manager/remote_input/01_remote_control_iife.js');
my $part  = source('lib/JawnOS/Manager/Part28.pm');
my $route = source('lib/JawnOS/Controller/manager_misc11.pm');
my $help  = source('perl/help/topics_web.pl');
my $script = "$root/scripts/remote_input_probe.pl";

# --- the switch -------------------------------------------------------------
like($tpl, qr/id="remote_input_probe"/, 'the accordion has a Trace input switch');
like($tpl, qr/id="remote_input_probe_state"/, 'and a line for its reading');
like($js, qr/localStorage\.setItem\('remote_input_probe'/, 'the switch is remembered in this browser');
like($js, qr/function traceBatch\(batch\)/, 'a traced batch carries a trace event');
like($js, qr/t: 'trace'/, 'which is a trace event');
like($js, qr/function probeNote\(probe\)/, 'the answer updates the reading');
like($js, qr/function screenScale\(target, source\)/, 'a relative step is scaled to the target screen');
like($js, qr/screenScale\(R\.screen, \{ width: srcW, height: srcH \}\)/, 'by the two screens\' ratio');

# --- the two managers -------------------------------------------------------
like($part, qr/sub remote_input_probe_start/, 'the target starts a probe before applying');
like($part, qr/sub remote_input_probe_finish/, 'and finishes it after');
like($part, qr/sub remote_input_probe_ack/, 'the sender records the answer');
like($part, qr/remote input probe source /, 'and logs its half');
like($route, qr/remote input probe target /, 'the target logs its half');
like($route, qr/remote_input_probe_start\(\$events\)/, 'the websocket route stamps the batch');
like($route, qr/probe => \$probe_done/, 'and sends the stamps home');
like($help, qr/Trace input, beside the sharing controls/, 'the help topic names the switch');
like($route, qr/local_monitor_start/, 'the target watches local input while the control socket is open');
like($route, qr/local_input_active/, 'and drops a remote frame while it is active');
like($part, qr/sub remote_input_release_held/, 'the remote-held keys are let go');
like($part, qr/sub remote_input_socket_local/, 'the sender pauses when the target says local input won');

# --- the reader -------------------------------------------------------------
ok(-f $script, 'the probe reader exists');
my ($fh, $tmp) = tempfile(SUFFIX => '.log', UNLINK => 1);
my @lines = (
	'[2026-11-29 12:00:00] [info] remote input probe source {"at":100,"id":1,"e2e":10,"rtt":5,"apply":3,"network":7,"n":2,"keys":1,"types":0,"dx":150,"dy":0,"rdx":100,"rdy":0,"sw":1000,"sh":800,"tw":1500,"th":1000}',
	'[2026-11-29 12:00:01] [info] remote input probe source {"at":200,"id":2,"e2e":20,"rtt":7,"apply":5,"network":15,"n":2,"keys":1,"types":0,"dx":300,"dy":0,"rdx":200,"rdy":0,"sw":1000,"sh":800,"tw":1500,"th":1000}',
	'[2026-11-29 12:00:02] [info] remote input probe source {"at":300,"id":3,"e2e":30,"rtt":9,"apply":7,"network":23,"n":2,"keys":1,"types":0,"dx":450,"dy":0,"rdx":300,"rdy":0,"sw":1000,"sh":800,"tw":1500,"th":1000}',
	'[2026-11-29 12:00:03] [info] remote input probe target {"at":400,"recv":1000,"done":1012,"traces":[]}',
	'not a probe line',
);
print {$fh} join("\n", @lines), "\n";
close $fh;

my $out = qx{$^X $script --file $tmp};
like($out, qr/samples: 3 source, 1 target/, 'the reader counts both halves');
like($out, qr/end-to-end\s+p50 20\s+p95 20\s+max 30 ms/, 'and reports the end-to-end band');
like($out, qr/other machine apply\s+p50 5/, 'and the target\'s own apply time');
like($out, qr/keyboard: 3 key event\(s\), 0 typed string/, 'and the keyboard events it carried');
like($out, qr/source fraction 0\.60, target fraction 0\.60/, 'the scaled step matches the source fraction');
like($out, qr/slowest end-to-end:/, 'and names the slowest samples');

my $json = qx{$^X $script --file $tmp --json};
my @rows = grep { length } split /\n/, $json;
is(scalar @rows, 4, '--json prints one row per probe line');
is(decode_json($rows[0])->{'side'}, 'source', 'with the side on each row');

my $one = qx{$^X $script --file $tmp --tail 1 --json};
is(scalar(grep { length } split /\n/, $one), 1, '--tail keeps only the newest rows');

# --- the screen ratio, run for real ----------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $harness = "$FindBin::Bin/lib/remote_input_scale.js";
	my $hout = `$node "$harness" "$root/public/js/manager/remote_input/01_remote_control_iife.js" 2>&1`;
	my $status = $? >> 8;
	my @checks = grep { /^(?:not )?ok / } split /\n/, $hout;
	ok(scalar @checks >= 7, 'the screen-ratio harness ran');
	for my $line (@checks) {
		my ($verdict, $name) = $line =~ /^(ok|not ok) (.*)$/;
		ok($verdict eq 'ok', $name);
	}
	is($status, 0, 'the screen-ratio harness exits clean');
}
else {
	diag('node is not installed; the behavioural screen-ratio checks are skipped');
}

done_testing();
