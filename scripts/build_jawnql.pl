#!/usr/bin/perl
# build_jawnql.pl - incremental builder for the jawnql sealed database engine.
#
# Slice 0d (job 713; docs/jawnql.md decision 16 and the "Modular workspace and
# build" section), with release-artifact staging from job 757. The engine is a
# workspace of small responsibility crates under engine/crates/jawnql-*. This
# is the jawnql counterpart of scripts/build_engine.pl / scripts/build_web.pl:
#
#   perl scripts/build_jawnql.pl              # test all crates, then stage artifacts
#   perl scripts/build_jawnql.pl --if-stale   # skip cargo when sources are fresh
#   perl scripts/build_jawnql.pl --check      # report manifests/members/artifacts
#   perl scripts/build_jawnql.pl --build      # release build + stage instead of test
#   perl scripts/build_jawnql.pl --only jawnql-fts --features fts,vector
#
# --if-stale is what a pull or supervisor start calls: a Perl/app-only change
# must not invoke cargo, and an FTS/service-only change rebuilds only that
# component and its dependents (cargo fingerprinting plus -p selection). A
# crate that declares a [[bin]] or a cdylib/staticlib [lib] is staged under
# perl/jawnql/ (gitignored, per machine, like perl/audio, perl/video, perl/web)
# with a .update sidecar beside it (version, channel, sha256, size, artifact)
# shaped like build_web.pl / build_engine.pl; a staged artifact that is at
# least as new as every jawnql source and its sidecar present is fresh.
# `jawnql_types::BUILD_VERSION` carries the repository VERSION that
# engine/crates/jawnql-types/build.rs stamps into the build. The shared target
# cache is $CARGO_TARGET_DIR or engine/target. A machine without a Rust
# toolchain prints "skip" and exits 0: the engine is optional until the
# service/FFI artifacts are packaged.

use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use File::Basename ();
use File::Copy qw(copy);
use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempfile);
use FindBin;

my $root     = File::Spec->rel2abs("$FindBin::Bin/..");
my $engine   = "$root/engine";
my $manifest = "$engine/Cargo.toml";
my $crates   = "$engine/crates";
my $target   = ( defined $ENV{CARGO_TARGET_DIR} && length $ENV{CARGO_TARGET_DIR} )
    ? $ENV{CARGO_TARGET_DIR} : "$engine/target";
my $stamp    = "$target/.jawnql-built.stamp";
# Per-machine staged artifacts and their .update sidecars (gitignored, like
# perl/audio, perl/video and perl/web).
my $out_dir  = "$root/perl/jawnql";
my $channel  = ( defined $ENV{JAWNQL_CHANNEL} && length $ENV{JAWNQL_CHANNEL} )
    ? $ENV{JAWNQL_CHANNEL} : 'working';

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

# The repository VERSION, trimmed (the number the staged .update sidecar
# carries; the binary itself carries it through jawnql-types/build.rs).
sub repo_version {
    my $version = '';
    if ( open my $vfh, '<', "$root/VERSION" ) {
        local $/;
        $version = <$vfh> // '';
        close $vfh;
    }
    $version =~ s/^\s+|\s+$//g;
    return $version;
}

# Read the artifact declarations from one crate manifest: package name, [[bin]]
# entries (name, path, required-features), [lib] name/crate-type and the feature
# names. The field set is the house's small subset; no general TOML parser.
sub read_crate_manifest {
    my ($name) = @_;
    my $info = { package => '', bins => [], lib => undef, features => [], default_features => [] };
    open my $fh, '<', "$crates/$name/Cargo.toml" or return $info;
    my $section = '';
    my $bin     = undef;
    my $lib     = undef;
    while ( my $line = <$fh> ) {
        $line =~ s/#.*//;
        $line =~ s/^\s+|\s+$//g;
        next unless length $line;
        if ( $line =~ /^\[\[([^\]]+)\]\]$/ ) {
            if ( $1 eq 'bin' ) {
                $bin = { name => '', path => '', required => 0, required_features => [] };
                push @{ $info->{bins} }, $bin;
                $section = 'bin';
            }
            else {
                $bin = undef;
                $section = 'other';
            }
            next;
        }
        if ( $line =~ /^\[([^\]]+)\]$/ ) {
            my $s = $1;
            if ( $s eq 'package' ) { $section = 'package'; $bin = undef }
            elsif ( $s eq 'lib' ) { $lib = { name => '', crate_types => [] }; $info->{lib} = $lib; $section = 'lib'; $bin = undef }
            elsif ( $s eq 'features' ) { $section = 'features'; $bin = undef }
            else { $section = 'other'; $bin = undef }
            next;
        }
        if ( $section eq 'package' ) {
            $info->{package} = $1 if !length $info->{package} && $line =~ /^name\s*=\s*"([^"]+)"/;
        }
        elsif ( $section eq 'bin' && $bin ) {
            $bin->{name} = $1 if $line =~ /^name\s*=\s*"([^"]+)"/;
            $bin->{path} = $1 if $line =~ /^path\s*=\s*"([^"]+)"/;
            if ( $line =~ /^required-features\s*=\s*\[([^\]]*)\]/ ) {
                $bin->{required} = 1;
                $bin->{required_features} = [ $1 =~ /"([^"]+)"/g ];
            }
            elsif ( $line =~ /^required-features\s*=/ ) {
                $bin->{required} = 1;
            }
        }
        elsif ( $section eq 'lib' && $lib ) {
            $lib->{name} = $1 if $line =~ /^name\s*=\s*"([^"]+)"/;
            if ( $line =~ /^crate-type\s*=\s*\[([^\]]*)\]/ ) {
                $lib->{crate_types} = [ $1 =~ /"([^"]+)"/g ];
            }
        }
        elsif ( $section eq 'features' ) {
            if ( $line =~ /^default\s*=\s*\[([^\]]*)\]/ ) {
                $info->{default_features} = [ $1 =~ /"([^"]+)"/g ];
            }
            elsif ( $line =~ /^([A-Za-z0-9_-]+)\s*=/ ) {
                push @{ $info->{features} }, $1;
            }
        }
    }
    close $fh;
    return $info;
}

sub exe_suffix { return $^O eq 'MSWin32' ? '.exe' : '' }

sub shared_lib_names {
    my ($libname) = @_;
    return ("$libname.dll")         if $^O eq 'MSWin32';
    return ("lib$libname.dylib")    if $^O eq 'darwin';
    return ("lib$libname.so");
}

sub static_lib_names {
    my ($libname) = @_;
    return ("$libname.lib") if $^O eq 'MSWin32';
    return ("lib$libname.a");
}

# Every staged artifact the workspace declares: a [[bin]] (or src/main.rs) in a
# crate, and a cdylib/staticlib [lib]. A required-features bin is staged when
# every feature it needs is a default feature of its crate (jawnqld is gated by
# the default `service` feature); a bin that needs a non-default optional
# feature is skipped: an optional subcommand is packaged by its own slice, not
# every pull.
sub declared_artifacts {
    my ($names) = @_;
    my @arts;
    for my $crate (@$names) {
        my $info = read_crate_manifest($crate);
        my $pkg  = length $info->{package} ? $info->{package} : $crate;
        my @bins = @{ $info->{bins} };
        if ( !@bins && -f "$crates/$crate/src/main.rs" ) {
            push @bins, { name => $pkg, path => 'src/main.rs', required => 0 };
        }
        my %default = map { $_ => 1 } @{ $info->{default_features} || [] };
        for my $bin (@bins) {
            if ( $bin->{required} ) {
                my @need = @{ $bin->{required_features} || [] };
                next unless @need && !grep { !$default{$_} } @need;
            }
            my $bin_name = length $bin->{name} ? $bin->{name} : $pkg;
            push @arts, {
                crate             => $crate,
                kind              => 'bin',
                label             => $bin_name,
                built             => $bin_name . exe_suffix(),
                out               => "$out_dir/$bin_name" . exe_suffix(),
                mode              => 0755,
                required_features => [ @{ $bin->{required_features} || [] } ],
            };
        }
        if ( $info->{lib} ) {
            my $libname = length $info->{lib}{name} ? $info->{lib}{name} : do {
                ( my $n = $pkg ) =~ s/-/_/g;
                $n;
            };
            for my $type ( @{ $info->{lib}{crate_types} } ) {
                next unless $type eq 'cdylib' || $type eq 'staticlib';
                my ($file) = $type eq 'cdylib' ? shared_lib_names($libname) : static_lib_names($libname);
                push @arts, {
                    crate => $crate,
                    kind  => 'lib',
                    label => $file,
                    built => $file,
                    out   => "$out_dir/$file",
                    mode  => 0644,
                };
            }
        }
    }
    return @arts;
}

# The component feature flag a crate declares for its own artifact seam
# (jawnql-cli -> cli, jawnql-ffi -> ffi, jawnql-service -> service): the staging
# build turns it on so an artifact gated by its feature still builds.
sub component_feature {
    my ($crate) = @_;
    return undef unless $crate =~ /^jawnql-(.+)$/;
    my $feat = $1;
    my $info = read_crate_manifest($crate);
    return undef unless grep { $_ eq $feat } @{ $info->{features} };
    return $feat;
}

# True when every declared artifact is staged, at least as new as the sources
# and has its .update sidecar beside it.
sub staged_fresh {
    my ($arts, $source) = @_;
    return 1 unless @$arts;
    for my $art (@$arts) {
        return 0 unless -f $art->{out};
        my $mtime = (stat($art->{out}))[9] || 0;
        return 0 if $source && $mtime < $source;
        return 0 unless -f "$art->{out}.update";
    }
    return 1;
}

# Stage one built artifact atomically into perl/jawnql/ and write its .update
# sidecar (the build_web.pl / build_engine.pl manifest shape) when the version
# and channel look like a release. A running process holds its own image on
# disk, so the copy goes to a temp file in the same directory and is renamed
# over the destination.
sub stage_artifact {
    my ($art, $built_path) = @_;
    my $out = $art->{out};
    make_path($out_dir) unless -d $out_dir;
    my ( $tmp_fh, $tmp ) = tempfile(
        File::Basename::basename($out) . '.XXXXXX', DIR => $out_dir, UNLINK => 0 );
    close $tmp_fh;
    if ( !copy( $built_path, $tmp ) || !chmod( $art->{mode}, $tmp ) || !rename( $tmp, $out ) ) {
        my $err = $!;
        unlink $tmp if -e $tmp;
        die "cannot stage $out: $err\n";
    }
    print "built: $out\n";

    my $version = repo_version();
    if ( $version =~ /^\d+\.\d+\.\d+$/ && $channel =~ /^(stable|working)$/ ) {
        open my $bfh, '<:raw', $out or die "cannot read $out: $!\n";
        local $/;
        my $bytes = <$bfh>;
        close $bfh;
        my $digest  = sha256_hex($bytes);
        my $size    = length $bytes;
        my $sidecar = "$out.update";
        my ( $sfh, $tmpm ) = tempfile(
            File::Basename::basename($out) . '.update.XXXXXX', DIR => $out_dir, UNLINK => 0 );
        print $sfh "version=$version channel=$channel sha256=$digest artifact=$art->{label} size=$size\n";
        close $sfh;
        if ( !rename( $tmpm, $sidecar ) ) {
            my $err = $!;
            unlink $tmpm if -e $tmpm;
            die "could not stage $sidecar: $err\n";
        }
        print "update-manifest: $sidecar (version=$version channel=$channel sha256=",
            substr( $digest, 0, 12 ), " size=$size)\n";
    }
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

my @names     = jawnql_crates();
my @artifacts = declared_artifacts(\@names);

# --check: manifest + member + staged-artifact report; no toolchain or build
# artifacts needed. A declared artifact that is not staged yet is reported, not
# fatal: a clean checkout runs this before any build.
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
    for my $art (@artifacts) {
        if ( -f $art->{out} && -f "$art->{out}.update" ) {
            print "staged: $art->{out}\n";
        }
        elsif ( -f $art->{out} ) {
            print "staged: $art->{out} (no .update sidecar)\n";
        }
        else {
            print "not staged: $art->{out}\n";
        }
    }
    print "artifacts: " . scalar(@artifacts) . "\n";
    print "members: " . scalar(@names) . "\n";
    exit($missing ? 1 : 0);
}

if (!@names) {
    print "skip: no jawnql crates under $crates\n";
    exit 0;
}

# Decide what this run does:
#   --build      release build + stage, no tests
#   --if-stale   tests only when the success stamp is behind the sources; the
#                staging build only when a declared artifact is behind them
#   default      tests, then stage when the workspace declares artifacts
my ($run_tests, $run_build);
if ($opt_build) {
    $run_tests = 0;
    $run_build = 1;
}
elsif ($opt_if_stale) {
    my $source      = newest_source_mtime(\@names);
    my $tests_fresh = -f $stamp && $source && (stat($stamp))[9] >= $source;
    my $arts_fresh  = staged_fresh(\@artifacts, $source);
    if ($tests_fresh && $arts_fresh) {
        print "fresh: jawnql crates (" . join(' ', @names) . ")\n";
        exit 0;
    }
    $run_tests = !$tests_fresh;
    $run_build = !$arts_fresh;
}
else {
    $run_tests = 1;
    $run_build = @artifacts ? 1 : 0;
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

$ENV{CARGO_TARGET_DIR} = $target;
my $profile = $opt_debug ? 'debug' : 'release';

if ( defined $only && length $only ) {
    my $pkg_manifest = "$crates/$only/Cargo.toml";
    if (!-f $pkg_manifest) {
        print "FAIL: unknown component '$only' (no $pkg_manifest)\n";
        exit 2;
    }
}

# Test run. With --only, run from that component's own manifest so --features
# applies to that package (the workspace root is the jawn-audio package, where
# the jawnql feature names do not exist). Without --only, select every jawnql
# member from the workspace root; cargo's fingerprinting then rebuilds only the
# crates whose own sources or reverse dependents changed.
if ($run_tests) {
    my @cmd;
    if ( defined $only && length $only ) {
        @cmd = ( $cargo, 'test', '--manifest-path', "$crates/$only/Cargo.toml", '-j', '4' );
        push @cmd, '--features', $features if defined $features && length $features;
    }
    else {
        my @pkg_args = map { ('-p', $_) } @names;
        @cmd = ( $cargo, 'test', '--manifest-path', $manifest, @pkg_args, '-j', '4' );
    }
    print "run: " . join(' ', @cmd) . "\n";
    my $rc = system(@cmd);
    if ($rc != 0) {
        my $exit = $? >> 8;
        print "FAIL: jawnql test exited $exit\n";
        exit($exit || 1);
    }
}

# Release build and staging of the declared artifacts. Each artifact crate is
# built from its own manifest so its component feature flag (cli/ffi/service)
# applies unambiguously; the shared CARGO_TARGET_DIR keeps fingerprints warm.
if ($run_build) {
    my @builds;    # { crate, arts }
    if ( defined $only && length $only ) {
        my @arts = grep { $_->{crate} eq $only } @artifacts;
        push @builds, { crate => $only, arts => \@arts };
    }
    elsif (@artifacts) {
        my %seen;
        for my $art (@artifacts) {
            next if $seen{ $art->{crate} }++;
            push @builds, {
                crate => $art->{crate},
                arts  => [ grep { $_->{crate} eq $art->{crate} } @artifacts ],
            };
        }
    }
    else {
        # No artifact-declaring crate yet: keep the workspace-wide build.
        my @pkg_args = map { ('-p', $_) } @names;
        my @cmd = ( $cargo, 'build', '--manifest-path', $manifest, @pkg_args, '-j', '4' );
        push @cmd, '--release' if !$opt_debug;
        print "run: " . join(' ', @cmd) . "\n";
        my $rc = system(@cmd);
        if ($rc != 0) {
            my $exit = $? >> 8;
            print "FAIL: jawnql build exited $exit\n";
            exit($exit || 1);
        }
    }

    for my $build (@builds) {
        my $crate = $build->{crate};
        my @cmd = ( $cargo, 'build', '--manifest-path', "$crates/$crate/Cargo.toml", '-j', '4' );
        push @cmd, '--release' if !$opt_debug;
        my $feat = ( defined $features && length $features )
            ? $features : component_feature($crate);
        if ( !defined $features || !length $features ) {
            my @feats = defined $feat && length $feat ? ($feat) : ();
            for my $art ( @{ $build->{arts} } ) {
                for my $need ( @{ $art->{required_features} || [] } ) {
                    push @feats, $need unless grep { $_ eq $need } @feats;
                }
            }
            $feat = join(',', @feats) if @feats;
        }
        push @cmd, '--features', $feat if defined $feat && length $feat;
        print "run: " . join(' ', @cmd) . "\n";
        my $rc = system(@cmd);
        if ($rc != 0) {
            my $exit = $? >> 8;
            print "FAIL: jawnql build exited $exit\n";
            exit($exit || 1);
        }
        for my $art ( @{ $build->{arts} } ) {
            my $built_path = "$target/$profile/$art->{built}";
            if ( !-f $built_path ) {
                print "note: $built_path missing after build; $art->{out} not staged\n";
                next;
            }
            stage_artifact($art, $built_path);
        }
    }
}

make_path($target) unless -d $target;
if (open(my $fh, '>', $stamp)) {
    print {$fh} "ok\n";
    close $fh;
}
my $what  = $run_tests && $run_build ? 'tests+build'
          : $run_build                ? 'build'
          :                             'tests';
my $built = $only ? $only : join(' ', @names);
print "built: jawnql $what ($built)\n";
exit 0;
