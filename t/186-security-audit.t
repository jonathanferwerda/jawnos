# tests-for: scripts/security_audit.pl qa/security/allowlist.json qa/systemd/jawnos-security-audit.service qa/systemd/jawnos-security-audit.timer
# covers:    The nightly audit runs clean on this tree, reports its vectors, leaves the
#           run where Configure -> Plat -> QA reads it, gates the host fixtures, and the
#           real allowlist pins its accepted findings by evidence.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP;

my $root = abs_path("$FindBin::Bin/..");

my $json = `perl "$root/scripts/security_audit.pl" --check --json --root "$root" 2>&1`;
my $rc = $? >> 8;
my $report = eval { JSON::PP->new->decode($json) };
ok($report, 'the audit emits a JSON report') or diag($json);
is($rc, 0, 'no new finding at or above high');
is($report->{'summary'}{'new_fail'}, 0, 'the summary reports no failing finding');
ok($report->{'summary'}{'ok'}, 'the summary is ok');
ok(ref $report->{'findings'} eq 'ARRAY' && scalar @{$report->{'findings'}} > 0,
	'it reports the vectors it checked');

my @legacy = grep { $_->{'id'} eq 'perl.console.string' } @{$report->{'findings'}};
is(scalar @legacy, 0, 'no console send is a JS string any more');

# The TLS rule reports the call, not the prose around it: a comment that names
# the call is not verification being disabled.
my @tls = grep { $_->{'id'} eq 'tls.insecure' } @{$report->{'findings'}};
ok(scalar @tls > 0, 'the tree keeps its genuine insecure-TLS calls');
ok(!(grep { $_->{'evidence'} =~ m{^\s*(?://|/\*|\*|#)} } @tls),
	'no comment-only line is reported as an insecure-TLS call');

my $allow_text = read_file("$root/qa/security/allowlist.json");
my $allow = eval { JSON::PP->new->decode($allow_text) };
ok(ref $allow eq 'ARRAY' && scalar @{$allow} > 0, 'the allowlist is a JSON list');

# The units put the audit in the QA lane: the same device gate and the same
# writable root as the rest of the nightly, so its report shows in the panel.
ok(-e "$root/qa/systemd/jawnos-security-audit.service", 'the service unit is present');
ok(-e "$root/qa/systemd/jawnos-security-audit.timer", 'the timer unit is present');
my $timer = read_file("$root/qa/systemd/jawnos-security-audit.timer");
like($timer, qr/04:45:00/, 'the timer runs nightly');
my $unit = read_file("$root/qa/systemd/jawnos-security-audit.service");
like($unit, qr/security_audit\.pl --write-report/, 'the unit runs the audit and writes a report');
like($unit, qr/^User=jawn$/m, 'the audit runs as the house user, not root');
like($unit, qr/JAWNOS_QA_ROOT=/, 'the unit names the QA root');
like($unit, qr/ExecCondition=.*device_target\.pl/, 'the unit is gated by the QA nightly choice');
unlike($unit, qr/^ReadWritePaths=\/root/m, 'it no longer writes to a root-only directory');

# --write-report leaves the run under the QA root, in the shape the panel reads.
my $qa = tempdir(CLEANUP => 1);
local $ENV{'JAWNOS_QA_ROOT'} = $qa;
system('perl', "$root/scripts/security_audit.pl", '--check', '--write-report', '--root', $root);
is($? >> 8, 0, 'the writing run exits clean');
my ($dir) = glob("$qa/reports/security/*");
ok($dir && -e "$dir/report.json" && -e "$dir/status.txt", 'report.json and status.txt land in the QA root')
	or diag("no report under $qa/reports/security");
SKIP: {
	skip 'no report to read', 4 unless $dir && -e "$dir/report.json";
	my $doc = eval { JSON::PP->new->decode(scalar read_file("$dir/report.json")) } || {};
	is($doc->{'kind'}, 'security', 'the report is the security kind');
	is($doc->{'schedule'}, 'nightly', 'and says it is nightly');
	is(scalar read_file("$dir/status.txt"), "ok\n", 'a clean run writes the ok status');
	is($doc->{'sections'}[0]{'title'}, 'Findings', 'it carries the findings table the panel renders');
}

# --- host fixtures ---------------------------------------------------------
# The SSH comment is the whole tail of the line, not its last word: an accepted
# two-word comment must not be reported, and a stranger must be.
my $hostdir = tempdir(CLEANUP => 1);
write_file("$hostdir/authorized_keys", join "\n",
	'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyBlobOne jawnos-dev nightly',
	'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureKeyBlobTwo stranger@laptop',
	'');
write_file("$hostdir/ss.txt", join "\n",
	'Netid State  Recv-Q Send-Q Local Address:Port Peer Address:Port Process',
	'tcp   LISTEN 0      4096   0.0.0.0:39001      0.0.0.0:*',
	'tcp   LISTEN 0      4096   127.0.0.1:39002    0.0.0.0:*',
	'tcp   LISTEN 0      100    *:8022             *:*',
	'udp   UNCONN 0      0      0.0.0.0:41641      0.0.0.0:*',
	'');
# --no-host-packages skips dpkg -V: on a hosted runner the package check
# hashes the whole image and takes ~8 minutes under load, crossing the
# suite's per-test timeout. The host fixtures here are keys and listeners.
my $host_json = `perl "$root/scripts/security_audit.pl" --host --no-host-packages --json --root "$root" --authorized-keys-file "$hostdir/authorized_keys" --ss-file "$hostdir/ss.txt" 2>/dev/null`;
my $host_report = eval { JSON::PP->new->decode($host_json) } || {};
my @host_findings = @{ $host_report->{'findings'} || [] };
my @keys = grep { $_->{'id'} eq 'host.ssh.key' } @host_findings;
is(scalar @keys, 1, 'only the unknown SSH key is reported') or diag($host_json);
is($keys[0]{'evidence'}, 'stranger@laptop', 'the unknown comment is the whole tail');
ok(!(grep { $_->{'evidence'} =~ /jawnos-dev nightly/ } @keys), 'a two-word accepted comment is not reported');
my @public = grep { $_->{'id'} eq 'host.public_listener' } @host_findings;
my %public_ports = map { $_->{'evidence'} =~ /(\d+)/ ? ($1 => 1) : () } @public;
ok($public_ports{'39001'}, 'an unexpected 0.0.0.0 bind is reported');
ok(!$public_ports{'39002'}, 'a loopback bind is not reported');
ok(!$public_ports{'8022'}, 'a known static port is not reported');
ok(!$public_ports{'41641'}, 'the tailscale port is not reported');

# The real allowlist pins every eval it accepts by evidence, so a reflow above
# the entry cannot break the trunk and a new instance cannot inherit it.
my @eval_entries = grep { $_->{'id'} eq 'perl.eval.string' || $_->{'id'} eq 'js.eval' } @{ $allow };
ok(scalar @eval_entries >= 4, 'the accepted evals are listed');
ok(!(grep { defined $_->{'line'} } @eval_entries), 'and none is pinned by line');
ok(!(grep { !defined $_->{'evidence'} || !length $_->{'evidence'} } @eval_entries),
	'each accepted eval is pinned by evidence');
my %eval_pin = map { $_->{'evidence'} => 1 } @eval_entries;
is(scalar keys %eval_pin, scalar @eval_entries, 'no two accepted evals share one pin');
my @js = grep { $_->{'id'} eq 'js.eval' } @{$report->{'findings'}};
is(scalar @js, 2, 'the console router carries the two accepted evals');
ok(!(grep { !$_->{'known'} } @js), 'both are known through their evidence-pinned entries');
ok(-f "$root/public/js/office/vendor/pdf.min.js", 'the vendored PDF bundle is present');
ok(!(grep { ($_->{'path'} // '') =~ m{(?:^|/)vendor/|\.min\.js\z} } @js),
	'a vendored or minified bundle is not reported as a house eval');

# The accepted-by-design TLS fallbacks are evidence-pinned too: the entry names
# the source line, so a reflow cannot break the trunk and a new insecure call
# cannot inherit the accepted one. Twenty-seven entries cover twenty-nine
# findings because Remote's helper line appears in two branches under one entry
# and Lan's identical line appears in nearby_position and operator_door_push
# under another.
my @tls_entries = grep { $_->{'id'} eq 'tls.insecure' } @{$allow};
is(scalar @tls_entries, 27, 'the accepted insecure-TLS sites are listed');
ok(!(grep { !defined $_->{'evidence'} || !length $_->{'evidence'} } @tls_entries),
	'each accepted insecure-TLS site is pinned by evidence');
ok(!(grep { defined $_->{'line'} } @tls_entries), 'none is pinned by line');
my %tls_pin = map { (($_->{'path'} // '') . "\0" . $_->{'evidence'}) => 1 } @tls_entries;
is(scalar keys %tls_pin, scalar @tls_entries, 'no two accepted insecure-TLS sites share a path and pin');
is(scalar @{$allow}, 32, 'the allowlist carries thirty-two evidence-pinned entries');
is($report->{'summary'}{'known'}, 34, 'thirty-four findings are known by evidence');

# The run marks those twenty-nine known (two entries each cover two findings).
# The firmware no longer disables verification: each board pins the house CA
# (firmware/house_ca.h, t/282), so the thirteen firmware calls are gone and
# every insecure-TLS finding left is an evidence-pinned design site.
my @tls_known = grep { $_->{'known'} } @tls;
is(scalar @tls_known, 29, 'the accepted insecure-TLS findings are known');
my $design_path = qr{^(?:lib/JawnOS/Domain/(?:Tunnel|Lan)\.pm|lib/JawnOS/Domain/Device\.pm|lib/JawnOS/Controller/manager_configure2\.pm|perl/tunnel\.pl)$};
my $firmware_path = qr{^(?:jp|jt|jw)/};
my @design = grep { $_->{'path'} =~ $design_path } @tls;
is(scalar @design, 6, 'the reviewed design sites are still reported');
ok(!(grep { !$_->{'known'} } @design), 'the design sites are known through their evidence-pinned entries');
my @firmware = grep { $_->{'path'} =~ $firmware_path } @tls;
is(scalar @firmware, 0, 'no board disables certificate verification any more');
my @unallowed = grep { !$_->{'known'} } @tls;
is(scalar @unallowed, 0, 'no unallowed insecure-TLS finding remains');

done_testing();
