# tests-for: scripts/build_jawnql.pl engine/crates/jawnql-types/build.rs engine/crates/jawnql-types/src/lib.rs lib/JawnOS/Domain/Git.pm docs/jawnql.md docs/AGENTS-restart.md .gitignore
# covers:    jawnql job 757 (docs/jawnql.md "Artifact staging"):
#            scripts/build_jawnql.pl stages every [[bin]] / cdylib-staticlib [lib] a crate
#            declares atomically under perl/jawnql/ with a .update sidecar (version, channel,
#            sha256, size, artifact), stages a required-features bin when its required
#            features are all default features of the crate (jawnqld under `service`)
#            and leaves a non-default optional bin to its own slice, enables
#            the component feature for the staging build, keeps --if-stale fresh for a
#            Perl/app-only change and for a staged artifact that is already newer than the
#            sources, and let jawnql-types/build.rs stamp VERSION into BUILD_VERSION.

use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/build_jawnql.pl";

sub file_text {
    my ($path) = @_;
    return '' unless -f $path;
    open my $fh, '<', $path or return '';
    local $/;
    my $text = <$fh>;
    close $fh;
    return $text;
}

sub write_text {
    my ( $path, $text ) = @_;
    open my $fh, '>', $path or die "write $path: $!";
    print {$fh} $text;
    close $fh;
}

sub capture {
    my @cmd = @_;
    my $err = gensym;
    my $pid = open3( my $in, my $out, $err, @cmd );
    close $in;
    my $select = IO::Select->new( $out, $err );
    my $stdout = '';
    my $stderr = '';
    while ( $select->count ) {
        my @ready = $select->can_read(60);
        last unless @ready;
        for my $handle (@ready) {
            my $read = sysread( $handle, my $chunk, 65536 );
            if ( !defined $read || $read == 0 ) { $select->remove($handle); next }
            if ( fileno($handle) == fileno($out) ) { $stdout .= $chunk }
            else { $stderr .= $chunk }
        }
    }
    close $out;
    close $err;
    waitpid( $pid, 0 );
    return ( $? >> 8, $stdout, $stderr );
}

sub parse_sidecar {
    my ($path) = @_;
    my $text = file_text($path);
    chomp $text;
    return { map { split /=/, $_, 2 } split /\s+/, $text };
}

# ---- real worktree: VERSION stamp, gitignore, watcher gate, script syntax ----
ok( -f $script, 'scripts/build_jawnql.pl exists' );
my ( $src_rc, $src_out, $src_err ) = capture( $^X, '-c', $script );
is( $src_rc, 0, 'build_jawnql.pl passes perl -c' ) or diag $src_err;

my $check_rc = 0;
my $check_out = '';
( $check_rc, $check_out ) = capture( $^X, $script, '--check' );
is( $check_rc, 0, 'build_jawnql.pl --check exits 0 on the real workspace' );
like( $check_out, qr/^artifacts: \d+$/m, '--check reports the declared artifact count' );

my $build_rs = file_text("$root/engine/crates/jawnql-types/build.rs");
like( $build_rs, qr/JAWNQL_VERSION/, 'jawnql-types/build.rs emits JAWNQL_VERSION' );
like( $build_rs, qr/rerun-if-changed/, 'build.rs reruns when VERSION changes' );
like( $build_rs, qr/join\("VERSION"\)/, 'build.rs reads the repository VERSION' );

my $types_lib = file_text("$root/engine/crates/jawnql-types/src/lib.rs");
like( $types_lib, qr/option_env!\("JAWNQL_VERSION"\)/,
    'jawnql-types carries BUILD_VERSION from the stamped JAWNQL_VERSION' );
like( $types_lib, qr/pub const BUILD_VERSION/, 'BUILD_VERSION is public' );

like( file_text("$root/.gitignore"), qr{^/perl/jawnql/$}m,
    '.gitignore ignores the staged jawnql artifacts' );

my $git_pm = file_text("$root/lib/JawnOS/Domain/Git.pm");
my $restage_pm = file_text("$root/scripts/restage_engines.pl");
like( $restage_pm, qr/rust_cargo \|\| -x '\.\/perl\/jawnql\/jawnql'/,
    'the shared restager builds jawnql when cargo is present or an artifact is already staged' );
like( $git_pm, qr/restage_engines\.pl/, 'and the watcher runs the shared restager' );

# ---- fake-cargo fixture: staging, sidecars and freshness ----
my $dir = tempdir( CLEANUP => 1 );
make_path( "$dir/scripts", "$dir/engine/crates", "$dir/fake-bin", "$dir/target", "$dir/public" );
copy( $script, "$dir/scripts/build_jawnql.pl" ) or die "copy script: $!";
write_text( "$dir/VERSION", "0.9.42\n" );
write_text( "$dir/engine/Cargo.toml", "[workspace]\nmembers = []\n" );

my %crates = (
    'jawnql-types' => {
        toml => <<'TOML',
[package]
name = "jawnql-types"
version = "0.1.0"
edition = "2021"

[lib]
name = "jawnql_types"
path = "src/lib.rs"
TOML
        files => { 'src/lib.rs' => "pub const CRATE_NAME: &str = \"jawnql-types\";\n" },
    },
    'jawnql-cli' => {
        toml => <<'TOML',
[package]
name = "jawnql-cli"
version = "0.1.0"
edition = "2021"

[lib]
name = "jawnql_cli"
path = "src/lib.rs"

[features]
cli = []

[[bin]]
name = "jawnql"
path = "src/main.rs"
TOML
        files => {
            'src/lib.rs'   => "pub const CRATE_NAME: &str = \"jawnql-cli\";\n",
            'src/main.rs'  => "fn main() {}\n",
        },
    },
    'jawnql-ffi' => {
        toml => <<'TOML',
[package]
name = "jawnql-ffi"
version = "0.1.0"
edition = "2021"

[lib]
name = "jawnql_ffi"
path = "src/lib.rs"
crate-type = ["lib", "cdylib"]

[features]
ffi = []
TOML
        files => { 'src/lib.rs' => "pub const CRATE_NAME: &str = \"jawnql-ffi\";\n" },
    },
    'jawnql-service' => {
        toml => <<'TOML',
[package]
name = "jawnql-service"
version = "0.1.0"
edition = "2021"

[lib]
name = "jawnql_service"
path = "src/lib.rs"

[features]
default = ["service"]
service = []

[[bin]]
name = "jawnqld"
path = "src/main.rs"
required-features = ["service"]
TOML
        files => {
            'src/lib.rs'  => "pub const CRATE_NAME: &str = \"jawnql-service\";\n",
            'src/main.rs' => "fn main() {}\n",
        },
    },
    'jawnql-optbin' => {
        toml => <<'TOML',
[package]
name = "jawnql-optbin"
version = "0.1.0"
edition = "2021"

[lib]
name = "jawnql_optbin"
path = "src/lib.rs"

[features]
opt = []

[[bin]]
name = "jawnql-opt"
path = "src/main.rs"
required-features = ["opt"]
TOML
        files => {
            'src/lib.rs'  => "pub const CRATE_NAME: &str = \"jawnql-optbin\";\n",
            'src/main.rs' => "fn main() {}\n",
        },
    },
);

for my $name ( keys %crates ) {
    my $base = "$dir/engine/crates/$name";
    make_path("$base/src");
    write_text( "$base/Cargo.toml", $crates{$name}{toml} );
    for my $rel ( keys %{ $crates{$name}{files} } ) {
        my $path = "$base/$rel";
        my ( $parent ) = $path =~ m{^(.*)/[^/]+$};
        make_path($parent) if defined $parent && !-d $parent;
        write_text( $path, $crates{$name}{files}{$rel} );
    }
}

# Source mtimes in the past: a staged artifact (written at "now") must be newer.
my $PAST = 1000;
sub normalise_sources {
    my @files;
    for my $dirp ( "$dir/engine/Cargo.toml", "$dir/VERSION" ) {
        push @files, $dirp if -f $dirp;
    }
    for my $name ( keys %crates ) {
        for my $rel ( keys %{ $crates{$name}{files} } ) {
            push @files, "$dir/engine/crates/$name/$rel";
        }
    }
    utime( $PAST, $PAST, $_ ) for @files;
}
normalise_sources();

my $cargo_log = "$dir/cargo.log";
my $fake_cargo = "$dir/fake-bin/cargo";
write_text( $fake_cargo, <<'PERL' );
#!/usr/bin/env perl
use strict;
use warnings;
open my $log, '>>', $ENV{CARGO_LOG} or die "log: $!";
print {$log} "cargo @ARGV\n";
close $log;
if ( @ARGV && $ARGV[0] eq '--version' ) {
    print "cargo 1.99.1 (fake)\n";
    exit 0;
}
if ( @ARGV && $ARGV[0] eq 'build' ) {
    my $args    = join ' ', @ARGV;
    my $profile = ( $args =~ /--release/ ) ? 'release' : 'debug';
    my $out     = "$ENV{CARGO_TARGET_DIR}/$profile";
    mkdir $out unless -d $out;
    if ( $args =~ /jawnql-cli/ ) {
        my $f = "$out/jawnql";
        open my $fh, '>', $f or die "write $f: $!";
        print {$fh} "#!/bin/sh\necho jawnql fake\n";
        close $fh;
        chmod 0755, $f;
    }
    if ( $args =~ /jawnql-ffi/ ) {
        my $f = "$out/libjawnql_ffi.so";
        open my $fh, '>', $f or die "write $f: $!";
        print {$fh} "ELF fake ffi\n";
        close $fh;
    }
    if ( $args =~ /jawnql-service/ ) {
        my $f = "$out/jawnqld";
        open my $fh, '>', $f or die "write $f: $!";
        print {$fh} "#!/bin/sh\necho jawnqld fake\n";
        close $fh;
        chmod 0755, $f;
    }
}
exit 0;
PERL
chmod 0755, $fake_cargo or die "chmod fake cargo: $!";

local $ENV{CARGO}         = $fake_cargo;
local $ENV{CARGO_TARGET_DIR} = "$dir/target";
local $ENV{CARGO_LOG}     = $cargo_log;
local $ENV{PATH}          = "$dir/fake-bin:$ENV{PATH}";
delete $ENV{JAWNQL_CHANNEL};

sub run_build {
    my (@args) = @_;
    return capture( $^X, "$dir/scripts/build_jawnql.pl", @args );
}
sub log_text { return file_text($cargo_log) }
sub clear_log { open my $fh, '>', $cargo_log or die "clear log: $!"; close $fh }

my $cli_out = "$dir/perl/jawnql/jawnql";
my $ffi_out = "$dir/perl/jawnql/libjawnql_ffi.so";

# --check before any build: both artifacts are declared but not staged.
my ( $c0, $o0, $e0 ) = run_build('--check');
is( $c0, 0, 'fixture --check exits 0 before staging' ) or diag $e0, $o0;
like( $o0, qr/^artifacts: 3$/m, 'fixture --check counts the declared artifacts' );
like( $o0, qr/^members: 5$/m, 'fixture --check counts the crates' );
like( $o0, qr/^not staged: .*\/perl\/jawnql\/jawnql$/m, 'the cli bin is reported not staged' );
like( $o0, qr/^not staged: .*\/perl\/jawnql\/jawnqld$/m, 'the default-feature required bin is reported not staged' );
like( $o0, qr/^not staged: .*\/perl\/jawnql\/libjawnql_ffi\.so$/m, 'the ffi cdylib is reported not staged' );
unlike( $o0, qr/^staged:/m, 'nothing is reported staged yet' );

# First --if-stale: stale, so tests then the staging builds run.
my ( $c1, $o1, $e1 ) = run_build('--if-stale');
is( $c1, 0, 'stale --if-stale exits 0' ) or diag $e1, $o1;
my $log1 = log_text();
like( $log1, qr/cargo test --manifest-path \S*engine\/Cargo\.toml .*-p jawnql-cli/s,
    'stale run tests the workspace members' );
like( $log1, qr{cargo build --manifest-path \S*jawnql-cli/Cargo\.toml -j 4 --release --features cli},
    'staging builds the cli bin release with its component feature' );
like( $log1, qr{cargo build --manifest-path \S*jawnql-ffi/Cargo\.toml -j 4 --release --features ffi},
    'staging builds the ffi cdylib release with its component feature' );
like( $log1, qr{cargo build --manifest-path \S*jawnql-service/Cargo\.toml -j 4 --release --features service},
    'staging builds the jawnqld bin release with its default service feature' );
unlike( $log1, qr{cargo build --manifest-path \S*jawnql-types/Cargo\.toml},
    'a crate without artifacts is not staging-built' );
unlike( $log1, qr{cargo build --manifest-path \S*jawnql-optbin/Cargo\.toml},
    'a non-default required-features bin is left to its own slice' );
like( $o1, qr/^built: jawnql tests\+build /m, 'output reports the tests+build run' );
like( $o1, qr/^built: .*\/perl\/jawnql\/jawnql$/m, 'output reports the staged cli binary' );
like( $o1, qr/^update-manifest: .*\/perl\/jawnql\/jawnql\.update /m, 'output reports the cli sidecar' );

# The staged cli binary and its .update sidecar.
ok( -f $cli_out && -x $cli_out, 'the cli bin is staged and executable' );
my $cli_bytes = file_text($cli_out);
is( $cli_bytes, "#!/bin/sh\necho jawnql fake\n", 'the staged cli is the built binary' );
my $cli_side = parse_sidecar("$cli_out.update");
is( $cli_side->{version}, '0.9.42', 'the cli sidecar carries the repository VERSION' );
is( $cli_side->{channel}, 'working', 'the sidecar channel defaults to working' );
is( $cli_side->{artifact}, 'jawnql', 'the sidecar names the artifact' );
is( $cli_side->{sha256}, sha256_hex($cli_bytes), 'the sidecar sha256 matches the staged bin' );
is( $cli_side->{size}, length($cli_bytes), 'the sidecar size matches the staged bin' );

# The staged ffi cdylib and its sidecar.
ok( -f $ffi_out, 'the ffi cdylib is staged' );
ok( !-x $ffi_out, 'the staged library is not executable' );
my $ffi_bytes = file_text($ffi_out);
is( $ffi_bytes, "ELF fake ffi\n", 'the staged cdylib is the built library' );
my $ffi_side = parse_sidecar("$ffi_out.update");
is( $ffi_side->{artifact}, 'libjawnql_ffi.so', 'the ffi sidecar names the library' );
is( $ffi_side->{sha256}, sha256_hex($ffi_bytes), 'the ffi sidecar sha256 matches' );
is( $ffi_side->{size}, length($ffi_bytes), 'the ffi sidecar size matches' );

ok( !-e "$dir/perl/jawnql/jawnql-opt", 'a non-default required-features bin is not staged' );
my $daemon_out = "$dir/perl/jawnql/jawnqld";
ok( -f $daemon_out && -x $daemon_out, 'the jawnqld bin is staged and executable' );
my $daemon_bytes = file_text($daemon_out);
is( $daemon_bytes, "#!/bin/sh\necho jawnqld fake\n", 'the staged jawnqld is the built binary' );
my $daemon_side = parse_sidecar("$daemon_out.update");
is( $daemon_side->{version}, '0.9.42', 'the jawnqld sidecar carries the repository VERSION' );
is( $daemon_side->{artifact}, 'jawnqld', 'the jawnqld sidecar names the daemon' );
is( $daemon_side->{sha256}, sha256_hex($daemon_bytes), 'the jawnqld sidecar sha256 matches' );
is( $daemon_side->{size}, length($daemon_bytes), 'the jawnqld sidecar size matches' );
opendir( my $dh, "$dir/perl/jawnql" );
my @staged = sort grep { !/^\.\.?$/ } readdir($dh);
closedir $dh;
is( join( ',', @staged ), 'jawnql,jawnql.update,jawnqld,jawnqld.update,libjawnql_ffi.so,libjawnql_ffi.so.update',
    'no staging temp files are left behind' );

# --check after staging reports both artifacts staged.
my ( $c1b, $o1b, $e1b ) = run_build('--check');
is( $c1b, 0, 'fixture --check exits 0 after staging' );
like( $o1b, qr/^staged: .*\/perl\/jawnql\/jawnql$/m, '--check reports the cli bin staged' );
like( $o1b, qr/^staged: .*\/perl\/jawnql\/jawnqld$/m, '--check reports the jawnqld bin staged' );
like( $o1b, qr/^staged: .*\/perl\/jawnql\/libjawnql_ffi\.so$/m, '--check reports the ffi cdylib staged' );

# Immediate re-run: everything fresh, no cargo.
clear_log();
my ( $c2, $o2, $e2 ) = run_build('--if-stale');
is( $c2, 0, 'fresh --if-stale exits 0' ) or diag $e2, $o2;
like( $o2, qr/^fresh:/m, 'fresh run reports fresh' );
is( file_text($cargo_log), '', 'fresh run does not invoke cargo' );

# A Perl/app-only change is not a jawnql source: still fresh.
write_text( "$dir/public/app.js", "var app = 1;\n" );
my $future = time() + 50;
utime( $future, $future, "$dir/public/app.js" );
clear_log();
my ( $c3, $o3, $e3 ) = run_build('--if-stale');
is( $c3, 0, 'app-only change exits 0' );
like( $o3, qr/^fresh:/m, 'app-only change stays fresh' );
is( file_text($cargo_log), '', 'app-only change does not invoke cargo' );

# A newer jawnql source makes the staged artifact stale: rebuild + restage.
clear_log();
utime( $future, $future, "$dir/engine/crates/jawnql-cli/src/main.rs" );
my ( $c4, $o4, $e4 ) = run_build('--if-stale');
is( $c4, 0, 'stale source --if-stale exits 0' ) or diag $e4, $o4;
my $log4 = log_text();
like( $log4, qr/cargo build --manifest-path \S*jawnql-cli\/Cargo\.toml/,
    'a newer source rebuilds the staging artifact' );
normalise_sources();
clear_log();
my ( $c4b, $o4b ) = run_build('--if-stale');
is( $c4b, 0, 'fresh after restaging exits 0' );
like( $o4b, qr/^fresh:/m, 'fresh after restaging' );
is( file_text($cargo_log), '', 'no cargo once restaged' );

# JAWNQL_CHANNEL stamps the sidecar channel.
clear_log();
utime( $future, $future, "$dir/engine/crates/jawnql-ffi/src/lib.rs" );
{
    local $ENV{JAWNQL_CHANNEL} = 'stable';
    my ( $c5, $o5, $e5 ) = run_build('--if-stale');
    is( $c5, 0, 'channel --if-stale exits 0' ) or diag $e5, $o5;
}
is( parse_sidecar("$ffi_out.update")->{channel}, 'stable', 'JAWNQL_CHANNEL stamps the sidecar' );
normalise_sources();

# --build runs the release build + stage instead of the tests.
clear_log();
my ( $c6, $o6, $e6 ) = run_build('--build');
is( $c6, 0, '--build exits 0' ) or diag $e6, $o6;
my $log6 = log_text();
like( $log6, qr/cargo build --manifest-path \S*jawnql-cli\/Cargo\.toml -j 4 --release/,
    '--build runs a release build' );
unlike( $log6, qr/cargo test /, '--build skips the tests' );
like( $o6, qr/^built: jawnql build /m, '--build reports the build run' );

# --build --debug stages the debug artifact.
clear_log();
my ( $c7, $o7, $e7 ) = run_build( '--build', '--debug' );
is( $c7, 0, '--build --debug exits 0' ) or diag $e7, $o7;
my $log7 = log_text();
like( $log7, qr/cargo build --manifest-path \S*jawnql-cli\/Cargo\.toml -j 4 --features cli\n/,
    '--debug builds without --release' );
ok( -f "$dir/target/debug/jawnql", 'the debug artifact was built' );
ok( -f $cli_out, 'the debug artifact is staged' );

# --only selects one component for both the test and the staging build.
clear_log();
utime( $future, $future, "$dir/engine/crates/jawnql-ffi/src/lib.rs" );
my ( $c8, $o8, $e8 ) = run_build( '--if-stale', '--only', 'jawnql-ffi' );
is( $c8, 0, '--only jawnql-ffi exits 0' ) or diag $e8, $o8;
my $log8 = log_text();
like( $log8, qr{cargo build --manifest-path \S*jawnql-ffi/Cargo\.toml -j 4 --release --features ffi},
    '--only stages just that component' );
unlike( $log8, qr{cargo build --manifest-path \S*jawnql-cli/Cargo\.toml},
    '--only does not stage another component' );
normalise_sources();

done_testing();
