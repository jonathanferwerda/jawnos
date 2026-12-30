#!/usr/bin/perl
# A4.7 compatibility harness for the jawn-web JS runtime slices.
#
# Prints the A4 exit matrix rows (DOM/forms/events, fetch/XHR/WebSocket,
# storage/cookies, promises/timers/modules, error containment, hardening and
# the jawnjs conformance / shim-parse / real-page rows) with an honest status
# per backend (jawnjs, none) and per machine. The dependency-free
# `jawnjs` rows can be executed with `--run`; the engine core itself
# is covered by t/2105-jawn-web-engine.t.
#
#   perl scripts/jawn_web_harness.pl --list [--machine NAME]
#   perl scripts/jawn_web_harness.pl --json [--machine NAME]
#   perl scripts/jawn_web_harness.pl --run  [--machine NAME]
#
# A status of FAIL is a failure; SHIM-NEEDED is a recorded decision, not a
# failure. `--run` exits 1 only when a cargo test actually fails.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Spec;
use FindBin qw($Bin);

my $root = abs_path(File::Spec->catdir($Bin, File::Spec->updir));
my $manifest = File::Spec->catfile($root, 'engine', 'Cargo.toml');

my @BACKENDS = qw(jawnjs none);

# id, area, how verified, and the status per backend. Status is one of PASS,
# FAIL, SHIM-NEEDED, UNKNOWN. `--run` executes the jawnjs rows and refines
# their status from the real cargo result; without `--run` the table gives the
# recorded decision from the last run on the dev box (2026-12-25, job
# 00000327, job 00000885: every jawnjs row PASS — `a7_get_user_media` now
# rides the host permission broker's per-origin capture grant — and `none`
# rows are SHIM-NEEDED by design).
my @rows = (
    { id => 'runtime_seam', area => 'A4.0 JsRuntime seam, capabilities, conformance corpus',
      verify => 'jawnjs conformance + t/2105',
      status => { jawnjs => 'PASS', none => 'PASS' } },
    { id => 'script_lifecycle', area => 'A4.1 script discovery, defer/async, containment, watchdog',
      verify => 't/2105 script tests',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'event_loop', area => 'A4.2 timers, rAF, idle/visibility, microtasks',
      verify => 't/2105 timer/pump tests',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'dom_forms_events', area => 'A4.3 DOM, forms, events and window bindings',
      verify => 't/2105 DOM tests; a47 real-page DOM run',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'fetch_xhr_websocket', area => 'A4.3 fetch, XHR and WebSocket bindings',
      verify => 't/2105 network shim tests',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'storage_cookies', area => 'A4.4 cookie/storage policy and quotas',
      verify => 't/2105 policy tests',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'promises_timers_modules', area => 'A4.2 microtasks, timers and modules',
      verify => 'jawnjs conformance + t/2105 timer tests',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'error_containment', area => 'A4.1/A4.2/A4.5 script failure containment',
      verify => 't/2105 + a4_containment + a47 real-page untrusted failure',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'house_policy', area => 'A4.4 first-party vs untrusted capability policy',
      verify => 't/2105 policy + a47 real-page bridge refusal',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'hardening', area => 'A4.5 host boundary, integrity, re-entrancy, fuzz/soak',
      verify => 'jawn-web hardening unit + tests/a4_hardening.rs',
      status => { jawnjs => 'PASS', none => 'PASS' } },
    { id => 'jawnjs_runtime', area => 'A4.6 jawnjs parser/interpreter/host ABI/promises',
      verify => 'cargo test -p jawnjs',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'shim_parse', area => 'A4.6 every house shim script parses on jawnjs',
      verify => 'cargo test -p jawn-web --features jawnjs --test a47_jawnjs_wiring',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'real_page_check', area => 'A4.7 real Manager page boot in the live host loop (bridge, live socket wakeups) + measurement',
      verify => 'cargo test -p jawn-web --features jawnjs --test a47_real_page',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'backend_wiring', area => 'A4.7 backend selection + engine.py seam',
      verify => 't/2118 + tests/a47_jawnjs_wiring',
      status => { jawnjs => 'PASS', none => 'PASS' } },
    { id => 'jquery_native', area => 'A4.8 native jQuery-compatible core (selection, traversal, DOM, events)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a48_native_jquery',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'real_manager_js', area => 'A4.6 real Manager page scripts (jQuery UI load, Manager bundle parse budget)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a49_real_manager_js',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'a7_canvas2d', area => 'A7 canvas 2D shim (fillRect + getImageData)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a7_compat_harness',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'a7_webgl', area => 'A7 WebGL software raster shim (clear + readPixels)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a7_compat_harness',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'a7_rtc_datachannel', area => 'A7 RTC data channel shim (RTCPeerConnection/createDataChannel)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a7_compat_harness',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'a7_get_user_media', area => 'A7 getUserMedia capture shim (host grant wired to the permission broker)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a7_compat_harness + a7_get_user_media_grant',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'a7_mse', area => 'A7 MediaSource shim (addSourceBuffer + appendBuffer)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a7_compat_harness',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
    { id => 'a7_webaudio', area => 'A7 WebAudio graph shim (oscillator/gain/render)',
      verify => 'cargo test -p jawn-web --features jawnjs --test a7_compat_harness',
      status => { jawnjs => 'PASS', none => 'SHIM-NEEDED' } },
);

sub machine_label {
    for my $source ($ENV{JAWN_WEB_MACHINE}, do {
        my $host = '';
        if (open my $fh, '<', '/etc/hostname') {
            $host = do { local $/; <$fh> } // '';
            close $fh;
        }
        $host;
    }) {
        next unless defined $source;
        my $trimmed = $source;
        $trimmed =~ s/^\s+|\s+$//g;
        return $trimmed if length $trimmed;
    }
    return 'local';
}

sub cargo_bin {
    my $cargo = $ENV{CARGO} || '';
    return $cargo if length $cargo && -x $cargo;
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    return 'cargo' if $on_path;
    my $home = $ENV{HOME} || '';
    return "$home/.cargo/bin/cargo" if -x "$home/.cargo/bin/cargo";
    return '';
}

sub run_cargo_test {
    my ($cargo, @args) = @_;
    my $cmd = join(' ', map { quotearg($_) } ($cargo, 'test', '--offline', '--manifest-path', $manifest, @args));
    my $out = `$cmd 2>&1`;
    my $ok = ($? >> 8) == 0 && $out =~ /test result: ok/;
    return { ok => $ok ? 1 : 0, output => $out };
}

sub quotearg {
    my ($value) = @_;
    $value =~ s/'/'\\''/g;
    return "'$value'";
}

# Run the jawnjs rows the harness can execute; returns the results and the
# list of rows that actually failed (empty when cargo is missing).
sub run_rows {
    my ($cargo) = @_;
    return { skipped => 1, results => {}, failed => [] } unless length $cargo;
    my %results = (
        jawnjs_runtime => run_cargo_test($cargo, '-p', 'jawnjs'),
        shim_parse => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a47_jawnjs_wiring'
        ),
        real_page_check => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a47_real_page'
        ),
        jquery_native => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a48_native_jquery'
        ),
        real_manager_js => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a49_real_manager_js'
        ),
        a7_matrix => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a7_compat_harness'
        ),
        script_lifecycle => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a4_watchdog'
        ),
        event_loop => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a4_five_slices'
        ),
        dom_forms_events => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a4_five_slices_next'
        ),
        fetch_xhr_websocket => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--lib', 'net::'
        ),
        storage_cookies => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--lib', 'storage::'
        ),
        promises_timers_modules => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a4_slices_six'
        ),
        error_containment => run_cargo_test(
            $cargo, '-p', 'jawn-web', '--features', 'jawnjs', '--test', 'a4_containment'
        ),
    );
    my @failed;
    for my $id (qw(
        jawnjs_runtime shim_parse real_page_check jquery_native real_manager_js
        a7_matrix
        script_lifecycle event_loop dom_forms_events fetch_xhr_websocket
        storage_cookies promises_timers_modules error_containment
    )) {
        push @failed, $id unless $results{$id}{ok};
    }
    return { skipped => 0, results => \%results, failed => \@failed };
}

sub row_statuses {
    my ($row, $run) = @_;
    my %status = %{ $row->{status} };
    if ($run && !$run->{skipped}) {
        if (my $result = $run->{results}{ $row->{id} }) {
            $status{jawnjs} = $result->{ok} ? 'PASS' : 'FAIL';
        }
        if ($row->{id} eq 'error_containment') {
            $status{jawnjs} = $run->{results}{real_page_check}{ok} ? 'PASS' : 'FAIL';
        }
        if ($row->{id} =~ /^a7_/ && $run->{results}{a7_matrix}) {
            $status{jawnjs} = 'FAIL' unless $run->{results}{a7_matrix}{ok};
        }
    }
    return \%status;
}

sub json_escape {
    my ($s) = @_;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\r/\\r/g;
    $s =~ s/\t/\\t/g;
    return $s;
}

sub as_json {
    my ($machine, $run) = @_;
    my @parts;
    for my $row (@rows) {
        my $statuses = row_statuses($row, $run);
        my ($id, $area, $verify) = map { json_escape($_) } @{$row}{qw(id area verify)};
        my $backends = join(',', map {
            my $key = json_escape($_);
            my $value = json_escape($statuses->{$_});
            qq("$key":"$value")
        } @BACKENDS);
        my $default = json_escape($statuses->{jawnjs});
        push @parts,
            qq({"id":"$id","area":"$area","verify":"$verify","status":"$default",$backends});
    }
    my $backends = join(',', map { qq("$_") } @BACKENDS);
    return '{"harness":"jawn-web-a4","machine":"'
        . json_escape($machine)
        . '","backends":[' . $backends . '],"rows":['
        . join(',', @parts) . ']}';
}

sub print_list {
    my ($machine, $run) = @_;
    my @failed = $run && !$run->{skipped} ? @{ $run->{failed} } : ();
    print "jawn-web A4 compatibility harness\n";
    print "machine: $machine\n";
    print "backends: @BACKENDS\n\n";
    my $width = length('ROW');
    for my $row (@rows) {
        $width = length($row->{id}) if length($row->{id}) > $width;
    }
    $width = 22 if $width < 22;
    printf "%-${width}s %-12s %-12s %s\n", 'ROW', @BACKENDS, 'AREA';
    for my $row (@rows) {
        my $statuses = row_statuses($row, $run);
        printf "%-${width}s %-12s %-12s %s\n",
            $row->{id},
            (map { $statuses->{$_} } @BACKENDS),
            $row->{area};
        printf "%-${width}s %-12s %-12s verify: %s\n", '', '', '', $row->{verify};
    }
    if ($run && $run->{skipped}) {
        print "\nno cargo toolchain on this machine; --run skipped\n";
        return 0;
    }
    if (@failed) {
        print "\njawnjs rows failed: @failed\n";
        for my $id (@failed) {
            my $result = $run->{results}{$id};
            next unless $result;
            my @lines = split /\n/, $result->{output};
            print "  [$id]\n";
            print "    $_\n" for grep { /test result:|FAILED|error\[|failed:/ } @lines;
        }
        return 1;
    }
    print "\nSHIM-NEEDED rows are recorded decisions, not failures.\n";
    return 0;
}

my $machine = machine_label();
my $mode = '--list';
my @argv = @ARGV;
while (@argv) {
    my $next = shift @argv;
    if ($next eq '--machine') {
        $machine = shift(@argv) // '';
    } elsif ($next eq '--list' || $next eq '--json' || $next eq '--run') {
        $mode = $next;
    } elsif ($next eq '-h' || $next eq '--help') {
        $mode = '--list';
    } else {
        print STDERR "unknown argument: $next (use --list, --json or --run)\n";
        exit 2;
    }
}

if ($mode eq '--json') {
    print as_json($machine, undef), "\n";
    exit 0;
}
my $run = $mode eq '--run' ? run_rows(cargo_bin()) : undef;
exit print_list($machine, $run);
