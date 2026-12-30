#!/usr/bin/perl
# build_jawn_utility.pl - incremental builder for the jawn-utility controller binary.
#
# The utility controller model (engine/crates/jawn-utility) is a workspace member
# that ships one binary, `jawn-utility`, staged to perl/jawn-utility/ with a
# .update sidecar (version, channel, sha256, artifact, size) beside it, the same
# per-machine shape scripts/build_jawnql.pl / build_web.pl / build_engine.pl use.
#
#   perl scripts/build_jawn_utility.pl              # test the crate, then stage
#   perl scripts/build_jawn_utility.pl --if-stale   # skip cargo when sources are fresh
#   perl scripts/build_jawn_utility.pl --check      # report crate + staged binary
#   perl scripts/build_jawn_utility.pl --build      # release build + stage, no tests
#   perl scripts/build_jawn_utility.pl --debug      # debug profile instead of release
#
# --if-stale is what a pull or supervisor start calls: a Perl/app-only change
# must not invoke cargo, and a staged binary that is at least as new as the
# crate sources, the workspace manifest/lock and its .update sidecar is fresh
# (`fresh:`), otherwise it rebuilds and stages (`built:`). A machine without a
# Rust toolchain prints "skip: no Rust toolchain" and exits 0: the utility
# engine is optional until a machine chooses to run the Rust path.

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
my $crate    = 'jawn-utility';
my $crate_dir = "$engine/crates/$crate";
my $crate_manifest = "$crate_dir/Cargo.toml";
my $bin_name = 'jawn-utility';
my $target   = ( defined $ENV{CARGO_TARGET_DIR} && length $ENV{CARGO_TARGET_DIR} )
    ? $ENV{CARGO_TARGET_DIR} : "$engine/target";
my $out_dir  = "$root/perl/jawn-utility";
my $channel  = ( defined $ENV{JAWN_UTILITY_CHANNEL} && length $ENV{JAWN_UTILITY_CHANNEL} )
    ? $ENV{JAWN_UTILITY_CHANNEL} : 'working';

my @args = @ARGV;
my $opt_check    = scalar(grep { $_ eq '--check' } @args);
my $opt_if_stale = scalar(grep { $_ eq '--if-stale' } @args);
my $opt_build    = scalar(grep { $_ eq '--build' } @args);
my $opt_debug    = scalar(grep { $_ eq '--debug' } @args);

sub exe_suffix { return $^O eq 'MSWin32' ? '.exe' : '' }

# The staging destination: perl/jawn-utility/jawn-utility (0755, per machine).
sub out_path { return "$out_dir/$bin_name" . exe_suffix() }

# Newest mtime among the workspace manifest/lock and the crate sources. A
# missing source tree is 0, which makes --if-stale rebuild (and then fail
# honestly) rather than treat absent sources as fresh.
sub newest_source_mtime {
    my $newest = 0;
    my @roots = ( $manifest, "$engine/Cargo.lock", $crate_dir );
    for my $path (@roots) {
        next unless -e $path;
        if ( -d $path ) {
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

# The repository VERSION, trimmed (the number the staged .update sidecar carries).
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

# True when the staged binary is present, at least as new as the sources and
# has its .update sidecar beside it.
sub staged_fresh {
    my ($source) = @_;
    my $out = out_path();
    return 0 unless -f $out;
    return 0 if $source && ( ( (stat($out))[9] || 0 ) < $source );
    return 0 unless -f "$out.update";
    return 1;
}

# Stage the built binary atomically into perl/jawn-utility/ and write its
# .update sidecar when the version and channel look like a release. A running
# process holds its own image on disk, so the copy goes to a temp file in the
# same directory and is renamed over the destination.
sub stage_binary {
    my ($built_path) = @_;
    my $out = out_path();
    make_path($out_dir) unless -d $out_dir;
    my ( $tmp_fh, $tmp ) = tempfile(
        File::Basename::basename($out) . '.XXXXXX', DIR => $out_dir, UNLINK => 0 );
    close $tmp_fh;
    if ( !copy( $built_path, $tmp ) || !chmod( 0755, $tmp ) || !rename( $tmp, $out ) ) {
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
        print $sfh "version=$version channel=$channel sha256=$digest artifact=$bin_name size=$size\n";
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
    if ( $cargo eq 'cargo' ) {
        my $on_path = grep { -x File::Spec->catfile( $_, 'cargo' ) } File::Spec->path;
        my $local   = ( defined $ENV{HOME} && length $ENV{HOME} )
            ? "$ENV{HOME}/.cargo/bin/cargo" : '';
        $cargo = $local if !$on_path && length $local && -x $local;
    }
    return $cargo;
}

# --- --check: crate + manifest + staged-binary report; no toolchain needed ----
if ($opt_check) {
    my $missing = 0;
    if ( !-f $manifest ) {
        print "missing: $manifest\n";
        $missing = 1;
    }
    if ( -f $crate_manifest ) {
        print "ok: $crate\n";
    }
    else {
        print "missing: $crate ($crate_manifest)\n";
        $missing = 1;
    }
    my $out = out_path();
    if ( -f $out && -f "$out.update" ) {
        print "staged: $out\n";
    }
    elsif ( -f $out ) {
        print "staged: $out (no .update sidecar)\n";
    }
    else {
        print "not staged: $out\n";
    }
    print "artifacts: 1\n";
    exit( $missing ? 1 : 0 );
}

if ( !-f $manifest || !-f $crate_manifest ) {
    print "skip: no jawn-utility crate under $crate_dir\n";
    exit 0;
}

# Decide what this run does:
#   --build      release build + stage, no tests
#   --if-stale   skip when the staged binary is fresh, else build + stage
#   default      test the crate, then build + stage
my ( $run_tests, $run_build );
if ($opt_build) {
    $run_tests = 0;
    $run_build = 1;
}
elsif ($opt_if_stale) {
    my $source = newest_source_mtime();
    if ( $source && staged_fresh($source) ) {
        print "fresh: jawn-utility (" . out_path() . ")\n";
        exit 0;
    }
    $run_tests = 0;
    $run_build = 1;
}
else {
    $run_tests = 1;
    $run_build = 1;
}

my $cargo = cargo_bin();

# Toolchain check: no Rust is the ordinary optional-engine case. The list-form
# pipe open never invokes a shell.
{
    my $pid = open( my $ph, '-|', $cargo, '--version' );
    if ( !$pid ) {
        print "skip: no Rust toolchain ($cargo); the jawn-utility engine is optional\n";
        exit 0;
    }
    my $banner = <$ph> // '';
    close $ph;
    if ( $? != 0 ) {
        print "skip: no Rust toolchain ($cargo); the jawn-utility engine is optional\n";
        exit 0;
    }
    chomp $banner;
    print "$banner\n";
}

$ENV{CARGO_TARGET_DIR} = $target;
my $profile = $opt_debug ? 'debug' : 'release';

if ($run_tests) {
    my @cmd = ( $cargo, 'test', '--manifest-path', $manifest, '-p', $crate, '-j', '4' );
    print "run: " . join( ' ', @cmd ) . "\n";
    my $rc = system(@cmd);
    if ( $rc != 0 ) {
        my $exit = $? >> 8;
        print "FAIL: jawn-utility test exited $exit\n";
        exit( $exit || 1 );
    }
}

if ($run_build) {
    my @cmd = ( $cargo, 'build', '--manifest-path', $manifest, '-p', $crate, '-j', '4' );
    push @cmd, '--release' if !$opt_debug;
    print "run: " . join( ' ', @cmd ) . "\n";
    my $rc = system(@cmd);
    if ( $rc != 0 ) {
        my $exit = $? >> 8;
        print "FAIL: jawn-utility build exited $exit\n";
        exit( $exit || 1 );
    }
    my $built_path = "$target/$profile/$bin_name" . exe_suffix();
    if ( !-f $built_path ) {
        print "FAIL: $built_path missing after build\n";
        exit 1;
    }
    stage_binary($built_path);
}

my $what = $run_tests && $run_build ? 'tests+build'
         : $run_build                ? 'build'
         :                             'tests';
print "built: jawn-utility $what\n";
exit 0;
