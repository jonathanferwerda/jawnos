# tests-for: lib/JawnOS/Domain/CodeIndex.pm lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Domain/EvaluationIndex.pm
# covers:    jawnql slice 5 (job 00000881): the Perl vector read call sites
#            accept the legacy pack('f*') BLOB and the JQV1 row envelope for
#            the landed QuantizedVector min/step/int8-code layout, while a
#            malformed envelope falls back to lexical/BM25 scoring.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot read $path: $!\n";
    local $/;
    my $text = <$fh>;
    close $fh;
    return defined $text ? $text : '';
}

my @indexes = (
    [ 'CodeIndex',       'lib/JawnOS/Domain/CodeIndex.pm',       'CODE_INDEX_DECODE_VECTOR_BLOB' ],
    [ 'MemoryIndex',     'lib/JawnOS/Domain/MemoryIndex.pm',     'MEMORY_INDEX_DECODE_VECTOR_BLOB' ],
    [ 'EvaluationIndex', 'lib/JawnOS/Domain/EvaluationIndex.pm', 'EVALUATION_INDEX_DECODE_VECTOR_BLOB' ],
);

for my $index (@indexes) {
    my ($name, $rel, $var) = @$index;
    my $file = "$root/$rel";
    my $src = slurp($file);

    like($src, qr/our \$$var = sub \{/, "$name defines its vector BLOB decoder");
    like($src, qr/\$$var->\(/, "$name query scoring uses the decoder");
    unlike($src, qr/my \@vec = unpack\('f\*'/, "$name no longer unpacks query vectors directly");

    require $file;
    my $decoder = do { no strict 'refs'; ${"subs::$var"} };
    is(ref $decoder, 'CODE', "$name decoder is available as the package coderef");

    my @legacy = $decoder->(pack('f*', 0.25, -0.5, 1.0));
    is(scalar @legacy, 3, "$name decodes a legacy f32 BLOB");
    ok(abs($legacy[0] - 0.25) < 1e-6 && abs($legacy[1] + 0.5) < 1e-6 && abs($legacy[2] - 1.0) < 1e-6,
        "$name legacy f32 values survive unpack");

    my $envelope = 'JQV1' . pack('f< f<', 0.0, 0.5) . pack('c*', -128, 0, 127);
    my @quantized = $decoder->($envelope);
    is(scalar @quantized, 3, "$name decodes a JQV1 quantized envelope");
    is_deeply(\@quantized, [ 0.0, 64.0, 127.5 ], "$name reconstructs the int8 code values");

    is_deeply([ $decoder->(undef) ], [], "$name treats undef as no vector");
    is_deeply([ $decoder->('') ], [], "$name treats an empty BLOB as no vector");
    is_deeply([ $decoder->('JQV1') ], [], "$name refuses a truncated JQV1 header");
    is_deeply([ $decoder->('JQV1' . '1234') ], [], "$name refuses a short JQV1 header");
    is_deeply([ $decoder->('JQV1' . pack('f< f<', 0.0, 0.5)) ], [], "$name refuses a codeless JQV1 vector");
}

done_testing();
