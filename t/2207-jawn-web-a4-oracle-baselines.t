# tests-for: qa/ui/oracle_baselines.pl qa/ui/baselines/jawn-web.json qa/ui/baselines/chromium.json qa/ui/baselines/qtwebengine.json docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.5 jawn-oracle per-page baselines and the protocol-screen
#            sweep: the tracked baseline JSON, the recorder/checker script,
#            and a live check against the jawn-web oracle probe.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file write_file);
use JSON::PP ();

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/qa/ui/oracle_baselines.pl";
my $baseline = "$root/qa/ui/baselines/jawn-web.json";
my $manifest = "$root/engine/Cargo.toml";
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

ok(-f $script, 'the oracle baseline script exists');
is(system($^X, '-c', $script) >> 8, 0, 'the oracle baseline script compiles');
ok(-f $baseline, 'the tracked jawn-web baseline JSON exists');
my $doc = eval { JSON::PP->new->utf8->decode(scalar read_file($baseline)) };
is(ref $doc, 'HASH', 'the baseline JSON decodes');
is($doc->{'harness'}, 'jawn-oracle-baselines', 'the baseline names its harness');
is($doc->{'engine'}, 'jawnweb', 'the baseline names the engine');
my $bs = $doc->{'baselines'} || {};
ok(ref $bs eq 'HASH' && $bs->{'clean'} && $bs->{'dirty'} && $bs->{'charm'} && $bs->{'ui-clock'},
    'the baseline covers clean, dirty, charm and the ui-clock protocol screen');
is_deeply($bs->{'clean'}{'rules'}, [], 'the clean fixture has no findings');
like(join(',', @{ $bs->{'dirty'}{'rules'} || [] }), qr/unlabeled_controls/,
    'the dirty fixture records its finding rules');
is($bs->{'ui-clock'}{'mode'}, 'state', 'the protocol screen baseline is state mode');
like(join(',', @{ $bs->{'ui-clock'}{'rules'} || [] }), qr/unlabeled_controls/,
    'the protocol screen baseline records the unlabeled button');

like($engine_doc, qr/A4\.5 jawn-oracle per-page baselines/,
    'the engine design doc records the per-page baselines');
like($compat_doc, qr/A4\.5 jawn-oracle per-page baselines/,
    'the compatibility doc records the per-page baselines');

my $script_src = read_file($script);
like($script_src, qr/--engine/, 'the baseline recorder accepts another engine');
like($script_src, qr/--url/, 'and live page URLs');
like($script_src, qr/run_browser_page/, 'with Chromium/Qt WebEngine runners');
for my $eng (qw(chromium qtwebengine)) {
    my $path = "$root/qa/ui/baselines/$eng.json";
    ok(-f $path, "the tracked $eng baseline JSON exists");
    my $ed = eval { JSON::PP->new->utf8->decode(scalar read_file($path)) };
    is(ref $ed eq 'HASH' ? $ed->{'engine'} : undef, $eng, "the $eng baseline names its engine");
    like(join(',', @{ $ed->{'baselines'}{'charm'}{'rules'} || [] }), qr/visual_flat_palette/,
        "the $eng charm baseline records the flat palette rule");
    is_deeply($ed->{'baselines'}{'clean'}{'rules'}, [], "the $eng clean fixture has no findings");
}

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}
my $probe = "$root/engine/target/debug/examples/oracle_probe";

SKIP: {
    skip 'no cargo toolchain on this machine', 4 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $build = `'$cargo' build --offline --manifest-path '$manifest' -p jawn-web --example oracle_probe 2>&1`;
    is($? >> 8, 0, 'the jawn-web oracle probe builds') or diag($build);
    skip 'oracle_probe was not built', 3 unless -x $probe;

    my $out = `$^X '$script' --check --sweep --json 2>&1`;
    is($? >> 8, 0, 'the baseline check passes') or diag($out);
    my $res = eval { JSON::PP->new->decode($out) };
    is(ref $res eq 'HASH' && $res->{'exit'} == 0 && !@{ $res->{'mismatches'} || [] } ? 1 : 0,
        1, 'the JSON check reports no mismatches');

    my $dir = tempdir(CLEANUP => 1);
    my $bad = "$dir/bad.json";
    write_file($bad, JSON::PP->new->canonical->encode({
        harness => 'jawn-oracle-baselines',
        engine => 'jawnweb',
        baselines => {
            clean => { mode => 'html', rules => ['image_alt'], counts => { buttons => 99 } },
        },
    }));
    my $badout = `$^X '$script' --check --sweep --baseline '$bad' --json 2>&1`;
    is($? >> 8, 1, 'a mismatched baseline fails the check');
}

done_testing();
