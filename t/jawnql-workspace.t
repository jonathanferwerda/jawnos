# tests-for: scripts/build_jawnql.pl engine/Cargo.toml engine/Cargo.lock engine/crates/jawnql-types/ engine/crates/jawnql-codec/ engine/crates/jawnql-crypto/ engine/crates/jawnql-page/ engine/crates/jawnql-wal/ engine/crates/jawnql-storage/ engine/crates/jawnql-txn/ engine/crates/jawnql-sql-parser/ engine/crates/jawnql-planner/ engine/crates/jawnql-exec/ engine/crates/jawnql-functions/ engine/crates/jawnql-fts/ engine/crates/jawnql-cold/ engine/crates/jawnql-chunk/ engine/crates/jawnql-repl/ engine/crates/jawnql-service/ engine/crates/jawnql-ffi/ engine/crates/jawnql-cli/ engine/crates/jawnql-bench/ engine/crates/jawnql-jawncode/
# covers:    jawnql slice 0d (job 713, docs/jawnql.md decision 16 / "Modular workspace and build"):
#            the 20-crate jawnql workspace, the service/fts/vector/chunk/cli/ffi/fixtures feature
#            flags, and scripts/build_jawnql.pl --if-stale freshness plus per-component
#            -p / --only / --features selection. The real incremental A-B proof is recorded in
#            docs/jawnql.md; the fake-cargo fixture here pins the script's selection logic fast.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/build_jawnql.pl";
my @CRATES = qw(
    types codec crypto page wal storage txn sql-parser planner exec functions
    fts cold chunk repl service ffi cli bench jawncode
);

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

sub file_text {
    my ($path) = @_;
    return '' unless -f $path;
    open my $fh, '<', $path or return '';
    local $/;
    my $text = <$fh>;
    close $fh;
    return $text;
}

# ---- real worktree: script syntax, --check, and the 20-crate workspace ----
ok( -f $script, 'scripts/build_jawnql.pl exists' );

my ( $src_rc, $src_out, $src_err ) = capture( $^X, '-c', $script );
is( $src_rc, 0, 'build_jawnql.pl passes perl -c' ) or diag $src_err;

my ( $chk_rc, $chk_out, $chk_err ) = capture( $^X, $script, '--check' );
is( $chk_rc, 0, 'build_jawnql.pl --check exits 0 on the real workspace' ) or diag $chk_err, $chk_out;
like( $chk_out, qr/members: 20/, '--check reports 20 jawnql members' );

for my $c (@CRATES) {
    my $base = "$root/engine/crates/jawnql-$c";
    ok( -f "$base/Cargo.toml", "jawnql-$c has Cargo.toml" );
    ok( -f "$base/src/lib.rs", "jawnql-$c has src/lib.rs" );
}

my $manifest = file_text("$root/engine/Cargo.toml");
for my $c (@CRATES) {
    like( $manifest, qr/"crates\/jawnql-\Q$c\E"/, "engine workspace members include jawnql-$c" );
}

# Every jawnql member's cargo tests gate landings the same way the web,
# video and audio engines' do: a t/*.t wrapper selected by tests-for runs
# the real '$cargo' test ... -p jawnql-<crate> (the fake-cargo pins in
# this file and t/jawnql-build-artifacts.t do not count). A new crate
# without a wrapper fails here instead of shipping untested.
my @t_texts;
for my $t_file ( sort glob("$root/t/*.t") ) { # dir-claim: ok reads every test to lint the catalog, does not claim them
	next if $t_file =~ m{/(?:jawnql-workspace|jawnql-build-artifacts)\.t$};
	push @t_texts, file_text($t_file);
}
my $all_t = join("\n", @t_texts);
for my $c (@CRATES) {
	like( $all_t, qr/\$cargo' test[^\n]*-p jawnql-\Q$c\E\b/,
		"a t wrapper runs cargo test -p jawnql-$c" );
}

like( file_text("$root/engine/crates/jawnql-fts/Cargo.toml"),     qr/^fts\s*=/m,      'fts feature flag' );
like( file_text("$root/engine/crates/jawnql-fts/Cargo.toml"),     qr/^vector\s*=/m,   'vector feature flag' );
like( file_text("$root/engine/crates/jawnql-fts/Cargo.toml"),     qr/^fixtures\s*=/m, 'fixtures feature flag' );
like( file_text("$root/engine/crates/jawnql-chunk/Cargo.toml"),   qr/^chunk\s*=/m,    'chunk feature flag' );
like( file_text("$root/engine/crates/jawnql-service/Cargo.toml"), qr/^service\s*=/m,  'service feature flag' );
like( file_text("$root/engine/crates/jawnql-cli/Cargo.toml"),     qr/^cli\s*=/m,      'cli feature flag' );
like( file_text("$root/engine/crates/jawnql-ffi/Cargo.toml"),     qr/^ffi\s*=/m,      'ffi feature flag' );

# ---- fake-cargo tempdir: --if-stale freshness and component selection ----
my $dir = tempdir( CLEANUP => 1 );
make_path( "$dir/scripts", "$dir/engine/crates", "$dir/fake-bin", "$dir/target" );
copy( $script, "$dir/scripts/build_jawnql.pl" ) or die "copy script: $!";

open my $mf, '>', "$dir/engine/Cargo.toml" or die "manifest: $!";
print {$mf} "[workspace]\nmembers = []\n";
close $mf;

for my $c (qw(types fts storage)) {
    my $d = "$dir/engine/crates/jawnql-$c";
    make_path("$d/src");
    open my $cf, '>', "$d/Cargo.toml" or die "cargo toml $c: $!";
    my $features = ( $c eq 'fts' ) ? "\n[features]\nfts = []\nvector = []\nfixtures = []\n" : '';
    print {$cf} "[package]\nname = \"jawnql-$c\"\nversion = \"0.1.0\"\nedition = \"2021\"\n$features\n[dependencies]\n";
    close $cf;
    open my $lf, '>', "$d/src/lib.rs" or die "lib.rs $c: $!";
    print {$lf} "pub const CRATE_NAME: &str = \"jawnql-$c\";\n";
    close $lf;
}

my $cargo_log = "$dir/cargo.log";
my $fake_cargo = "$dir/fake-bin/cargo";
open my $fh, '>', $fake_cargo or die "fake cargo: $!";
print {$fh} <<'SH';
#!/bin/sh
echo "cargo $*" >> "$CARGO_LOG"
if [ "$1" = "--version" ]; then
    echo "cargo 1.99.1 (fake)"
fi
exit 0
SH
close $fh;
chmod 0755, $fake_cargo or die "chmod fake cargo: $!";

local $ENV{CARGO} = $fake_cargo;
local $ENV{CARGO_TARGET_DIR} = "$dir/target";
local $ENV{CARGO_LOG} = $cargo_log;
local $ENV{PATH} = "$dir/fake-bin:$ENV{PATH}";

sub run_fixture {
    my (@args) = @_;
    return capture( $^X, "$dir/scripts/build_jawnql.pl", @args );
}

# --check on the fixture, no toolchain needed.
my ( $c1, $o1, $e1 ) = run_fixture('--check');
is( $c1, 0, 'fixture --check exits 0' ) or diag $e1, $o1;
like( $o1, qr/ok: jawnql-types/, 'fixture --check lists a crate' );
like( $o1, qr/members: 3/, 'fixture --check counts 3 members' );

# No stamp yet: --if-stale runs cargo test over the members.
my ( $c2, $o2, $e2 ) = run_fixture('--if-stale');
is( $c2, 0, 'fixture --if-stale build exits 0' ) or diag $e2, $o2;
like( $o2, qr/run:.*cargo test/, 'stale tree invokes cargo test' );
like( $o2, qr/-p jawnql-types/, 'selects -p jawnql-types' );
like( $o2, qr/-p jawnql-fts/, 'selects -p jawnql-fts' );
ok( -f "$dir/target/.jawnql-built.stamp", 'freshness stamp written after build' );
my $log_after_build = file_text($cargo_log);
my $build_invocations = () = ( $log_after_build =~ /^cargo /mg );
cmp_ok( $build_invocations, '>=', 2, 'fake cargo logged version probe + test' );

like( $o2, qr/^built: jawnql /m, 'a successful run reports the built: line the git watcher logs' );

# Immediate re-run: stamp is current, no cargo invocation.
my ( $c3, $o3, $e3 ) = run_fixture('--if-stale');
is( $c3, 0, 'fresh --if-stale exits 0' ) or diag $e3, $o3;
like( $o3, qr/fresh:/, 'unchanged tree reports fresh' );
my $log_fresh = file_text($cargo_log);
my $fresh_invocations = () = ( $log_fresh =~ /^cargo /mg );
is( $fresh_invocations, $build_invocations, 'fresh run does not invoke cargo again' );

# A source newer than the stamp makes --only + features target that component's
# own manifest (so --features applies to it), without selecting other crates.
my $stamp_mtime = ( stat("$dir/target/.jawnql-built.stamp") )[9];
my $fts_src = "$dir/engine/crates/jawnql-fts/src/lib.rs";
my $newer = $stamp_mtime + 10;
utime( $newer, $newer, $fts_src ) or die "utime fts source: $!";

my ( $c4, $o4, $e4 ) = run_fixture( '--if-stale', '--only', 'jawnql-fts', '--features', 'fts,vector' );
is( $c4, 0, '--only jawnql-fts --features exits 0' ) or diag $e4, $o4;
like( $o4, qr{jawnql-fts/Cargo\.toml}, '--only builds from the component manifest' );
like( $o4, qr/--features fts,vector/, '--features passed through to cargo' );
unlike( $o4, qr/-p jawnql-storage/, '--only does not select unrelated crates via -p' );
my $log_only = file_text($cargo_log);
like( $log_only, qr{--manifest-path \S*jawnql-fts/Cargo\.toml.*--features fts,vector}s,
    'fake cargo received the fts manifest and features' );

done_testing();
