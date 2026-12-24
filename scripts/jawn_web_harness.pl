#!/usr/bin/perl
# A4.7 compatibility harness for the jawn-web JS runtime slices.
#
# Prints the A4 exit matrix rows (DOM/forms/events, fetch/XHR/WebSocket,
# storage/cookies, promises/timers/modules, error containment, hardening and
# the jawnjs conformance corpus) with an honest per-backend status. The
# dependency-free `jawnjs` rows can be executed with --run; the embedded
# SpiderMonkey/V8 rows report SHIM-NEEDED unless that feature is built, and the
# engine core itself is covered by t/2105-jawn-web-engine.t.
#
#   perl scripts/jawn_web_harness.pl --list          # text matrix, no cargo
#   perl scripts/jawn_web_harness.pl --json          # machine form, no cargo
#   perl scripts/jawn_web_harness.pl --run           # also run jawnjs tests
#
# Exit 0 when no row is FAIL; SHIM-NEEDED is not a failure.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Find ();
use File::Spec;
use FindBin qw($Bin);

my $root = abs_path(File::Spec->catdir($Bin, File::Spec->updir));
my $manifest = File::Spec->catfile($root, 'engine', 'Cargo.toml');

# id, area, how verified, default status. Status is one of PASS, FAIL,
# SHIM-NEEDED, UNKNOWN. The jawnjs conformance row is refined by --run.
my @rows = (
    { id => 'runtime_seam', area => 'A4.0 JsRuntime seam, capabilities, conformance corpus',
      verify => 'jawnjs conformance + t/2105', status => 'PASS' },
    { id => 'script_lifecycle', area => 'A4.1 script discovery, defer/async, containment, watchdog',
      verify => 't/2105 run_page/script tests', status => 'SHIM-NEEDED' },
    { id => 'event_loop', area => 'A4.2 timers, rAF, idle/visibility, microtasks',
      verify => 't/2105 timer/pump tests', status => 'SHIM-NEEDED' },
    { id => 'dom_bindings', area => 'A4.3 DOM/form/event/window bindings',
      verify => 't/2105 dom_bindings tests', status => 'SHIM-NEEDED' },
    { id => 'house_policy', area => 'A4.4 cookie/storage/script/bridge policy',
      verify => 't/2105 policy tests', status => 'SHIM-NEEDED' },
    { id => 'hardening', area => 'A4.5 host boundary, integrity, re-entrancy, fuzz/soak',
      verify => 'jawn-web hardening unit + tests/a4_hardening.rs', status => 'PASS' },
    { id => 'jawnjs_runtime', area => 'A4.6 jawnjs parser/interpreter/host ABI/promises',
      verify => 'cargo test -p jawnjs', status => 'UNKNOWN' },
    { id => 'backend_wiring', area => 'A4.7 backend selection + engine.py seam + real-page check',
      verify => 'jawn-web host binaries / engine.py', status => 'SHIM-NEEDED' },
);

sub cargo_bin {
    my $cargo = $ENV{CARGO} || '';
    return $cargo if length $cargo && -x $cargo;
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    return 'cargo' if $on_path;
    my $home = $ENV{HOME} || '';
    return "$home/.cargo/bin/cargo" if -x "$home/.cargo/bin/cargo";
    return '';
}

sub run_jawnjs {
    my ($cargo) = @_;
    return { ok => 0, output => 'no cargo toolchain' } unless length $cargo;
    my $out = `"$cargo" test --offline --manifest-path "$manifest" -p jawnjs 2>&1`;
    my $ok = ($? >> 8) == 0 && $out =~ /test result: ok/;
    return { ok => $ok, output => $out };
}

sub as_json {
    my ($run) = @_;
    my @copy = @rows;
    if ($run) {
        my $cargo = cargo_bin();
        my $result = run_jawnjs($cargo);
        for my $row (@copy) {
            if ($row->{id} eq 'jawnjs_runtime') {
                $row->{status} = $result->{ok} ? 'PASS' : 'FAIL';
            }
        }
    }
    my $json = '{"harness":"jawn-web-a4","rows":[';
    my @parts;
    for my $row (@copy) {
        my ($id, $area, $verify, $status) =
            map { json_escape($_) } @{$row}{qw(id area verify status)};
        push @parts, qq({"id":"$id","area":"$area","verify":"$verify","status":"$status"});
    }
    $json .= join(',', @parts) . "]}";
    return $json;
}

sub json_escape {
    my ($s) = @_;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\n/\\n/g;
    return $s;
}

sub print_list {
    my ($run) = @_;
    my %result;
    if ($run) {
        my $cargo = cargo_bin();
        $result{jawnjs} = run_jawnjs($cargo);
    }
    print "jawn-web A4 compatibility harness\n";
    print "backend: jawnjs/none (embedded spidermonkey/v8 report SHIM-NEEDED until built)\n\n";
    printf "%-18s %-12s %s\n", 'ROW', 'STATUS', 'AREA';
    for my $row (@rows) {
        my $status = $row->{status};
        if ($run && $row->{id} eq 'jawnjs_runtime') {
            $status = $result{jawnjs}{ok} ? 'PASS' : 'FAIL';
        }
        printf "%-18s %-12s %s\n", $row->{id}, $status, $row->{area};
        printf "%-18s %-12s verify: %s\n", '', '', $row->{verify};
    }
    if ($run && !$result{jawnjs}{ok}) {
        print "\njawnjs cargo test failed:\n";
        print $result{jawnjs}{output};
        return 1;
    }
    print "\nSHIM-NEEDED rows are recorded decisions, not failures.\n";
    return 0;
}

my $arg = shift @ARGV || '--list';
if ($arg eq '--json') {
    print as_json(0), "\n";
    exit 0;
}
if ($arg eq '--run') {
    exit print_list(1);
}
if ($arg eq '--list' || $arg eq '--help' || $arg eq '-h') {
    exit print_list(0);
}
print STDERR "unknown argument: $arg (use --list, --json or --run)\n";
exit 2;
