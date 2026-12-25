#!/usr/bin/perl
# jawnjs_corpus_report.pl - run the A4.6/A4.8 house-JavaScript compatibility
# report: parse every JavaScript file under public/js with the jawnjs parser.
#
#   perl scripts/jawnjs_corpus_report.pl [--json] [--root DIR] [--limit N]
#
# Wraps engine/crates/jawnjs/examples/parse_corpus.rs so the report is one
# command; the example stays the implementation and accepts the same flags.
# Use `cargo run --example runtime_probe` for the runtime built-in probe.
use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;

my $root = abs_path("$FindBin::Bin/..");
$ENV{'PATH'} = "$ENV{'HOME'}/.cargo/bin:" . ($ENV{'PATH'} // '')
    if -d "$ENV{'HOME'}/.cargo/bin";

exec(
    'cargo', 'run', '--offline',
    '--manifest-path', "$root/engine/Cargo.toml",
    '-p', 'jawnjs', '--example', 'parse_corpus', '--',
    @ARGV
) or die "jawnjs_corpus_report: cannot run cargo: $!\n";
