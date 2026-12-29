#!/usr/bin/perl
# build_jawnql.pl - incremental builder for the jawnql sealed database engine.
#
# Slice 0d (job 713; docs/jawnql.md decision 16 and the "Modular workspace and
# build" section). The engine is a workspace of small responsibility crates
# under engine/crates/jawnql-*. This is the jawnql counterpart of
# scripts/build_web.pl / scripts/build_engine.pl:
#
#   perl scripts/build_jawnql.pl              # cargo test all jawnql crates
#   perl scripts/build_jawnql.pl --if-stale   # skip cargo when sources are fresh
#   perl scripts/build_jawnql.pl --check      # report manifests/members, no cargo
#   perl scripts/build_jawnql.pl --build      # cargo build instead of test
#   perl scripts/build_jawnql.pl --only jawnql-fts --features fts,vector
#
# --if-stale is what a pull or supervisor start calls: a Perl/app-only change
# must not invoke cargo, and an FTS/service-only change rebuilds only that
# component and its dependents (cargo fingerprinting plus -p selection). The
# shared target cache is $CARGO_TARGET_DIR or engine/target. A machine without a
# Rust toolchain prints "skip" and exits 0: the engine is optional until the
# service/FFI artifacts are packaged.

use strict;
use warnings;

use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use FindBin;

my $root     = File::Spec->rel2abs("$FindBin::Bin/..");
my $engine   = "$root/engine";
my $manifest = "$engine/Cargo.toml";
my $crates   = "$engine/crates";
my $target   = ( defined $ENV{CARGO_TARGET_DIR} && length $ENV{CARGO_TARGET_DIR} )
    ? $ENV{CARGO_TARGET_DIR} : "$engine/target";
my $stamp    = "$target/.jawnql-built.stamp";

my @args = @ARGV;
my $opt_check    = scalar(grep { $_ eq '--check' } @args);
my $opt_if_stale = scalar(grep { $_ eq '--if-stale' } @args);
my $opt_build    = scalar(grep { $_ eq '--build' } @args);
my $opt_debug    = scalar(grep { $_ eq '--debug' } @args);

my ($only)     = map { $args[$_ + 1] } grep { $args[$_] eq '--only' } 0 .. $#args;
my ($features) = map { $args[$_ + 1] } grep { $args[$_] eq '--features' } 0 .. $#args;
for my $a (@args) {
    if ($a =~ /^--only=(.+)$/)     { $only = $1 }
    if ($a =~ /^--features=(.+)$/) { $features = $1 }
}

# Every engine/crates/jawnql-* directory that has a Cargo.toml. Sorted for
# stable -p order and for the --check / test assertions.
sub jawnql_crates {
    my @dirs;
    return @dirs unless -d $crates;
    opendir(my $dh, $crates) or return @dirs;
    for my $name ( sort readdir($dh) ) {
        next unless $name =~ /^jawnql-/;
        my $dir = "$crates/$name";
        next unless -d $dir && -f "$dir/Cargo.toml";
        push @dirs, $name;
    }
    closedir $dh;
    return @dirs;
}

# Newest mtime among the workspace manifest/lock and all jawnql crate sources.
# A missing source tree is 0, which makes --if-stale build (and then fail
# honestly) rather than treat absent sources as fresh.
sub newest_source_mtime {
    my ($names) = @_;
    my $newest = 0;
    my @roots = ( $manifest, "$engine/Cargo.lock", map { "$crates/$_" } @$names );
    for my $path (@roots) {
        next unless -e $path;
        if (-d $path) {
            File::Find::find(
                {
                    no_chdir => 1,
                    wanted   => sub {
                        return unless -f $_;
                        return if $File::Find::name =~ m{/target/};
                        my $mtime = (stat($_))[9];
                        $newest = $mtime if defined $mtime && $mtime > $newest;
                    },
                },
                $path
            );
        }
        else {
            my $mtime = (stat($path))[9];
            $newest = $mtime if defined $mtime && $mtime > $newest;
        }
    }
    return $newest;
}

sub cargo_bin {
    my $cargo = ( defined $ENV{CARGO} && length $ENV{CARGO} ) ? $ENV{CARGO} : 'cargo';
    if ($cargo eq 'cargo') {
        my $on_path = grep { -x File::Spec->catfile($_, 'cargo') } File::Spec->path;
        my $local   = ( defined $ENV{HOME} && length $ENV{HOME} )
            ? "$ENV{HOME}/.cargo/bin/cargo" : '';
        $cargo = $local if !$on_path && length $local && -x $local;
    }
    return $cargo;
}

my @names = jawnql_crates();

# --check: manifest + member report; no toolchain or build artifacts needed.
if ($opt_check) {
    my $missing = 0;
    if (!-f $manifest) {
        print "missing: $manifest\n";
        $missing = 1;
    }
    for my $name (@names) {
        if (-f "$crates/$name/Cargo.toml" && -f "$crates/$name/src/lib.rs") {
            print "ok: $name\n";
        }
        else {
            print "missing: $name (Cargo.toml/src/lib.rs)\n";
            $missing = 1;
        }
    }
    print "members: " . scalar(@names) . "\n";
    exit($missing ? 1 : 0);
}

if (!@names) {
    print "skip: no jawnql crates under $crates\n";
    exit 0;
}

# --if-stale: fresh when the success stamp is at least as new as every source.
# A Perl/app-only change leaves engine/ untouched, so this exits before cargo.
if ($opt_if_stale) {
    my $source = newest_source_mtime(\@names);
    if (-f $stamp && $source && (stat($stamp))[9] >= $source) {
        print "fresh: jawnql crates (" . join(' ', @names) . ")\n";
        exit 0;
    }
}

my $cargo = cargo_bin();

# Toolchain probe: no Rust is the ordinary optional-engine case. The list-form
# pipe open never invokes a shell.
{
    my $pid = open(my $ph, '-|', $cargo, '--version');
    if (!$pid) {
        print "skip: no Rust toolchain ($cargo); the jawnql engine is optional\n";
        exit 0;
    }
    my $banner = <$ph> // '';
    close $ph;
    if ($? != 0) {
        print "skip: no Rust toolchain ($cargo); the jawnql engine is optional\n";
        exit 0;
    }
    chomp $banner;
    print "$banner\n";
}

# Build/test command. With --only, run from that component's own manifest so
# --features applies to that package (the workspace root is the jawn-audio
# package, where the jawnql feature names do not exist). Without --only, select
# every jawnql member from the workspace root; cargo's fingerprinting then
# rebuilds only the crates whose own sources or reverse dependents changed.
my @cmd;
if ($only) {
    my $pkg_manifest = "$crates/$only/Cargo.toml";
    if (!-f $pkg_manifest) {
        print "FAIL: unknown component '$only' (no $pkg_manifest)\n";
        exit 2;
    }
    my $sub = $opt_build ? 'build' : 'test';
    @cmd = ( $cargo, $sub, '--manifest-path', $pkg_manifest, '-j', '4' );
    push @cmd, '--release' if $opt_build && !$opt_debug;
    push @cmd, '--features', $features if defined $features && length $features;
}
else {
    my @pkg_args = map { ('-p', $_) } @names;
    my $sub = $opt_build ? 'build' : 'test';
    @cmd = ( $cargo, $sub, '--manifest-path', $manifest, @pkg_args, '-j', '4' );
    push @cmd, '--release' if $opt_build && !$opt_debug;
}

$ENV{CARGO_TARGET_DIR} = $target;

print "run: " . join(' ', @cmd) . "\n";
my $rc = system(@cmd);
if ($rc != 0) {
    my $exit = $? >> 8;
    print "FAIL: jawnql " . ($opt_build ? 'build' : 'test') . " exited $exit\n";
    exit($exit || 1);
}

make_path($target) unless -d $target;
if (open(my $fh, '>', $stamp)) {
    print {$fh} "ok\n";
    close $fh;
}
my $built = $only ? $only : join(' ', @names);
print "ok: jawnql " . ($opt_build ? 'build' : 'tests') . " passed ($built)\n";
exit 0;
