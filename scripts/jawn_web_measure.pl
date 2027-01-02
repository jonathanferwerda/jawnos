#!/usr/bin/perl
# A4.5 per-machine measurement runner for jawn-web.
#
# Runs `engine/crates/jawn-web/examples/measure_page.rs` (or
# `measure_jquery.rs` with `--jquery`) on this machine, or on a peer resolved
# through `scripts/remote_machine.pl` by signatorial, and prints the one-line
# JSON Measurement record (startup/frame/active ms, frames, CPU ms, RSS KiB,
# machine, backend). `--out FILE` appends the JSON line to a report file.
#
#   perl scripts/jawn_web_measure.pl [--runtime NAME] [--frames N]
#       [--width N] [--height N] [--machine LABEL] [--out FILE] [--json]
#   perl scripts/jawn_web_measure.pl --jquery native|external|gated [...]
#   perl scripts/jawn_web_measure.pl --threads [...]
#   perl scripts/jawn_web_measure.pl --peer laptop [--peer-root DIR] [...]
#   perl scripts/jawn_web_measure.pl --peer phone --jquery native [...]
#
# The peer needs a checkout carrying the measure_page example (land the branch
# or run it from a worktree on that machine). The default peer root is
# `~/jawnos`. Android peers have no cargo and cannot execute binaries from app
# data, so they are measured by cross-building the `jawn-web-measure` cdylib
# with the NDK, copying the stripped aarch64 library to the peer and running it
# with `LD_PRELOAD` (the library's constructor prints the JSON and exits). Use
# `--preload` to force that path or `--no-preload` to force the cargo path.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Spec;
use FindBin qw($Bin);

my $root = abs_path(File::Spec->catdir($Bin, File::Spec->updir));
my $remote = File::Spec->catfile($root, 'scripts', 'remote_machine.pl');

my %opt = (
    runtime => 'jawnjs',
    frames => 30,
    width => 480,
    height => 160,
    machine => '',
    out => '',
    peer => '',
    peer_root => '~/jawnos',
    jquery => '',
    threads => 0,
    ime => 0,
    a11y => 0,
    preload => 0,
    no_preload => 0,
    json => 0,
);

sub usage {
    return <<'USAGE';
jawn_web_measure.pl - A4.5 per-machine jawn-web measurement

  perl scripts/jawn_web_measure.pl [--runtime NAME] [--frames N]
      [--width N] [--height N] [--machine LABEL] [--out FILE] [--json]
      [--jquery native|external|gated]
  perl scripts/jawn_web_measure.pl --peer MACHINE [--peer-root DIR] [...]

  --runtime NAME   jawnjs (default) or none
  --frames N       frames to measure (default 30)
  --width N        frame width (default 480)
  --height N       frame height (default 160)
  --machine LABEL  JAWN_WEB_MACHINE passed to the example
  --out FILE       append the JSON line to FILE
  --json           print only the JSON line (default: the same line)
  --jquery MODE    run the A4.8.5 jQuery page (native/external/gated)
  --threads        run the A4.9.5 threads page (jawnos.spawn and Office parse)
  --ime            run the A8 Android host IME composition/commit probe (Android preload)
  --a11y           run the A9.2 Android accessibility dump/focus/click/set-text/scroll probe (Android preload)
  --peer MACHINE   run on a JawnOS peer resolved by remote_machine.pl
  --peer-root DIR  the peer's checkout root (default ~/jawnos)
  --preload        force the Android LD_PRELOAD runner
  --no-preload     force the peer cargo runner
USAGE
}

my @argv = @ARGV;
while (@argv) {
    my $arg = shift @argv;
    if ($arg eq '-h' || $arg eq '--help') {
        print usage();
        exit 0;
    }
    if ($arg eq '--json') {
        $opt{json} = 1;
        next;
    }
    if ($arg eq '--threads') {
        $opt{threads} = 1;
        next;
    }
    if ($arg eq '--ime') {
        $opt{ime} = 1;
        next;
    }
    if ($arg eq '--a11y') {
        $opt{a11y} = 1;
        next;
    }
    if ($arg eq '--preload') {
        $opt{preload} = 1;
        next;
    }
    if ($arg eq '--no-preload') {
        $opt{no_preload} = 1;
        next;
    }
    if ($arg =~ /^--(runtime|frames|width|height|machine|out|peer|peer-root|jquery)$/) {
        my $key = $1;
        $key =~ s/-/_/g;
        my $value = shift(@argv);
        if (!defined $value) {
            print STDERR "jawn_web_measure: $arg wants a value\n";
            exit 2;
        }
        $opt{$key} = $value;
        next;
    }
    print STDERR "jawn_web_measure: unknown option: $arg\n";
    exit 2;
}

if (($opt{threads} ? 1 : 0) + ($opt{ime} ? 1 : 0) + ($opt{a11y} ? 1 : 0) + (length $opt{jquery} ? 1 : 0) > 1) {
    print STDERR "jawn_web_measure: --threads, --ime, --a11y and --jquery are mutually exclusive\n";
    exit 2;
}

sub shellquote {
    my ($value) = @_;
    $value =~ s/'/'\\''/g;
    return "'$value'";
}

sub resolve_ndk {
    for my $var (qw(ANDROID_NDK_HOME NDK_HOME ANDROID_NDK_ROOT)) {
        return $ENV{$var}
            if defined $ENV{$var} && length $ENV{$var} && -d $ENV{$var};
    }
    my @roots;
    push @roots, "$ENV{HOME}/android-sdk/ndk" if defined $ENV{HOME};
    push @roots, "$ENV{ANDROID_SDK_ROOT}/ndk" if defined $ENV{ANDROID_SDK_ROOT};
    push @roots, "$ENV{HOME}/Android/Sdk/ndk" if defined $ENV{HOME};
    for my $base (@roots) {
        next unless -d $base;
        opendir(my $dh, $base) or next;
        my @versions = sort grep { !/^\./ && -d File::Spec->catdir($base, $_) } readdir($dh);
        closedir $dh;
        for my $version (reverse @versions) {
            my $dir = File::Spec->catdir($base, $version);
            return $dir if -d $dir;
        }
    }
    return undef;
}

sub ndk_host_bin {
    my ($ndk) = @_;
    my $prebuilt = File::Spec->catdir($ndk, 'toolchains', 'llvm', 'prebuilt');
    opendir(my $dh, $prebuilt) or return undef;
    my @hosts = sort grep { !/^\./ && -d File::Spec->catdir($prebuilt, $_) } readdir($dh);
    closedir $dh;
    @hosts = sort {
        ($a eq 'linux-x86_64' ? 0 : 1) <=> ($b eq 'linux-x86_64' ? 0 : 1)
    } @hosts;
    for my $host (@hosts) {
        my $bin = File::Spec->catdir($prebuilt, $host, 'bin');
        return $bin if -d $bin;
    }
    return undef;
}

sub peer_cd_shell {
    my ($dir) = @_;
    if ($dir =~ m{^~/(.*)$}) {
        my $rest = $1;
        $rest =~ s/(["\\$`])/\\$1/g;
        return '"$HOME/' . $rest . '"';
    }
    return shellquote($dir);
}

sub peer_is_android {
    my ($peer) = @_;
    my $probe = 'test -f /system/build.prop && echo android';
    my $cmd = join(' ', map { shellquote($_) } ('perl', $remote, 'ssh', $peer, '--', $probe));
    my $out = `$cmd 2>/dev/null`;
    return ($out // '') =~ /android/ ? 1 : 0;
}

my $output;
my $command;
my $preload = $opt{preload}
    || (!$opt{no_preload} && length $opt{peer} && peer_is_android($opt{peer}));

if ($opt{ime} && !$preload) {
    print STDERR "jawn_web_measure: --ime runs through the Android preload runner; pass --peer MACHINE (Android)\n";
    exit 2;
}
if ($opt{a11y} && !$preload) {
    print STDERR "jawn_web_measure: --a11y runs through the Android preload runner; pass --peer MACHINE (Android)\n";
    exit 2;
}
if ($preload) {
    if (!length $opt{peer}) {
        print STDERR "jawn_web_measure: --preload needs --peer MACHINE\n";
        exit 2;
    }
    my $ndk = resolve_ndk();
    if (!defined $ndk) {
        print STDERR "jawn_web_measure: no Android NDK (set ANDROID_NDK_HOME or install one under ~/android-sdk/ndk)\n";
        exit 1;
    }
    my $host_bin = ndk_host_bin($ndk);
    my $api = 26;
    my $clang = defined $host_bin ? File::Spec->catfile($host_bin, "aarch64-linux-android$api-clang") : undef;
    my $clangxx = defined $host_bin ? File::Spec->catfile($host_bin, "aarch64-linux-android$api-clang++") : undef;
    my $ar = defined $host_bin ? File::Spec->catfile($host_bin, 'llvm-ar') : undef;
    my $strip = defined $host_bin ? File::Spec->catfile($host_bin, 'llvm-strip') : undef;
    for my $tool ($clang, $clangxx, $ar, $strip) {
        if (!defined $tool || !-x $tool) {
            print STDERR "jawn_web_measure: the NDK at $ndk is missing the aarch64 clang/llvm tools\n";
            exit 1;
        }
    }
    my $target_dir = (defined $ENV{CARGO_TARGET_DIR} && length $ENV{CARGO_TARGET_DIR})
        ? $ENV{CARGO_TARGET_DIR}
        : File::Spec->catdir($root, 'engine', 'target');
    my $cargo_dir = (grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '')) ? '' : '$HOME/.cargo/bin:';
    my @build = (
        'cargo', 'build', '--offline', '--release',
        '--manifest-path', 'engine/Cargo.toml',
        '-p', 'jawn-web-measure', '--target', 'aarch64-linux-android', '-j', '4',
    );
    my $build_cmd = 'cd ' . shellquote($root)
        . ' && PATH="' . $cargo_dir . '$PATH"'
        . ' ANDROID_NDK_HOME=' . shellquote($ndk)
        . ' CC_aarch64_linux_android=' . shellquote($clang)
        . ' CXX_aarch64_linux_android=' . shellquote($clangxx)
        . ' AR_aarch64_linux_android=' . shellquote($ar)
        . ' CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=' . shellquote($clang)
        . ' ' . join(' ', map { shellquote($_) } @build);
    my $build_out = `$build_cmd 2>&1`;
    my $build_status = $? >> 8;
    if ($build_status != 0) {
        print STDERR $build_out if defined $build_out && length $build_out;
        print STDERR "jawn_web_measure: preload build failed (exit $build_status)\n";
        exit 1;
    }
    my $so = File::Spec->catdir($target_dir, 'aarch64-linux-android', 'release', 'libjawn_web_measure.so');
    if (!-f $so) {
        print STDERR "jawn_web_measure: missing $so after the preload build\n";
        exit 1;
    }
    my $stripped = "$so.stripped";
    my $strip_status = system($strip, '-o', $stripped, $so);
    if ($strip_status != 0 || !-f $stripped) {
        print STDERR "jawn_web_measure: llvm-strip failed on $so\n";
        exit 1;
    }
    my $copy_inner = 'base64 -d > "$HOME/libjawn_web_measure.so" && chmod 755 "$HOME/libjawn_web_measure.so"';
    my $copy_cmd = 'base64 -w0 ' . shellquote($stripped)
        . ' | ' . join(' ', map { shellquote($_) } ('perl', $remote, 'ssh', $opt{peer}, '--', $copy_inner));
    my $copy_out = `$copy_cmd 2>&1`;
    if (($? >> 8) != 0) {
        print STDERR $copy_out if defined $copy_out && length $copy_out;
        print STDERR "jawn_web_measure: cannot copy the preload library to $opt{peer}\n";
        exit 1;
    }

    my $mode = $opt{ime} ? 'ime' : ($opt{a11y} ? 'a11y' : (length $opt{jquery} ? $opt{jquery} : ($opt{threads} ? 'threads' : 'base')));
    my %envs = (
        JAWN_MEASURE_PRELOAD => '1',
        JAWN_MEASURE_MODE => $mode,
        JAWN_RUNTIME => $opt{runtime},
        JAWN_MEASURE_FRAMES => $opt{frames},
        JAWN_MEASURE_WIDTH => $opt{width},
        JAWN_MEASURE_HEIGHT => $opt{height},
    );
    $envs{JAWN_WEB_MACHINE} = $opt{machine} if length $opt{machine};
    my $env_str = join(' ', map { $_ . '=' . shellquote($envs{$_}) } sort keys %envs)
        . ' LD_PRELOAD="$HOME/libjawn_web_measure.so" ';
    my $inner = 'cd ' . peer_cd_shell($opt{peer_root}) . ' && ' . $env_str . 'sh -c true';
    $command = join(' ', map { shellquote($_) } ('perl', $remote, 'ssh', $opt{peer}, '--', $inner));
} else {
    my $example = length $opt{jquery} ? 'measure_jquery' : 'measure_page';
    my @cargo_args = (
        'cargo', 'run', '--offline',
        '--manifest-path', 'engine/Cargo.toml',
        '-p', 'jawn-web', '--features', 'jawnjs',
        '--example', $example, '--',
        '--runtime', $opt{runtime},
        '--frames', $opt{frames},
        '--width', $opt{width},
        '--height', $opt{height},
    );
    push @cargo_args, '--mode', $opt{jquery} if length $opt{jquery};
    push @cargo_args, '--mode', 'threads' if $opt{threads};

    my $env_prefix = '';
    if (length $opt{machine}) {
        $env_prefix .= 'JAWN_WEB_MACHINE=' . shellquote($opt{machine}) . ' ';
    }

    if (length $opt{peer}) {
        my $inner = 'cd ' . peer_cd_shell($opt{peer_root})
            . ' && PATH="$HOME/.cargo/bin:$PATH" ' . $env_prefix
            . join(' ', map { shellquote($_) } @cargo_args);
        $command = join(' ', map { shellquote($_) } ('perl', $remote, 'ssh', $opt{peer}, '--', $inner));
    } else {
        my $cargo_dir = (grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '')) ? '' : '$HOME/.cargo/bin:';
        $command = 'cd ' . shellquote($root)
            . ' && PATH="' . $cargo_dir . '$PATH" ' . $env_prefix
            . join(' ', map { shellquote($_) } @cargo_args);
    }
}

$output = `$command 2>&1`;
my $status = $? >> 8;
my @json = grep { /^\{.*\}$/ } split /\n/, ($output // '');
if ($status != 0 || !@json) {
    print STDERR $output if defined $output && length $output;
    print STDERR "jawn_web_measure: measurement failed (exit $status)\n";
    exit 1;
}
my $record = $json[-1];
print "$record\n";
if (length $opt{out}) {
    open my $fh, '>>', $opt{out} or do {
        print STDERR "jawn_web_measure: cannot append to $opt{out}: $!\n";
        exit 1;
    };
    print {$fh} "$record\n";
    close $fh;
}
exit 0;
