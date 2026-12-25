#!/usr/bin/perl
# A4.5 per-machine measurement runner for jawn-web.
#
# Runs `engine/crates/jawn-web/examples/measure_page.rs` on this machine, or on
# a peer resolved through `scripts/remote_machine.pl` by signatorial, and prints
# the one-line JSON Measurement record (startup/frame/active ms, frames, CPU
# ms, RSS KiB, machine, backend). `--out FILE` appends the JSON line to a
# report file.
#
#   perl scripts/jawn_web_measure.pl [--runtime NAME] [--frames N]
#       [--width N] [--height N] [--machine LABEL] [--out FILE] [--json]
#   perl scripts/jawn_web_measure.pl --jquery native|external|gated [...]
#   perl scripts/jawn_web_measure.pl --peer laptop [--peer-root DIR] [...
#
# The peer needs a checkout carrying the measure_page example (land the branch
# or run it from a worktree on that machine). The default peer root is
# `~/jawnos`.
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
  --peer MACHINE   run on a JawnOS peer resolved by remote_machine.pl
  --peer-root DIR  the peer's checkout root (default ~/jawnos)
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

sub shellquote {
    my ($value) = @_;
    $value =~ s/'/'\\''/g;
    return "'$value'";
}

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

my $env_prefix = '';
if (length $opt{machine}) {
    $env_prefix .= 'JAWN_WEB_MACHINE=' . shellquote($opt{machine}) . ' ';
}

my $command;
if (length $opt{peer}) {
    my $peer_cd;
    if ($opt{peer_root} =~ m{^~/(.*)$}) {
        my $rest = $1;
        $rest =~ s/(["\\$`])/\\$1/g;
        $peer_cd = '"$HOME/' . $rest . '"';
    } else {
        $peer_cd = shellquote($opt{peer_root});
    }
    my $inner = 'cd ' . $peer_cd
        . ' && PATH="$HOME/.cargo/bin:$PATH" ' . $env_prefix
        . join(' ', map { shellquote($_) } @cargo_args);
    $command = join(' ', map { shellquote($_) } ('perl', $remote, 'ssh', $opt{peer}, '--', $inner));
} else {
    my $cargo_dir = (grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '')) ? '' : '$HOME/.cargo/bin:';
    $command = 'cd ' . shellquote($root)
        . ' && PATH="' . $cargo_dir . '$PATH" ' . $env_prefix
        . join(' ', map { shellquote($_) } @cargo_args);
}

my $output = `$command 2>&1`;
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
