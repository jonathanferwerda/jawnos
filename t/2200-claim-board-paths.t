# tests-for: templates/apps/intelligence/claim_board.html.ep
# covers:    the claim board's search text reads a claim's paths as one
#           arrayref, not a list inside the scalar ternary - a claim with
#           several paths made `@{ 4 }` die and returned 500 when the IDE's
#           Claims pane (or /manager/ide/folder_selector in Claims mode) drew.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");

unlike($board, qr/\? \@\{\$c->\{'paths'\}\} : \[\]/,
	'no claim row passes a flattened path list into the array dereference');

my @safe = $board =~ /\@\{ \(ref \$c->\{'paths'\} eq 'ARRAY'\) \? \$c->\{'paths'\} : \[\] \}/g;
is(scalar @safe, 2, 'the active and stale claim rows both dereference the paths arrayref');

my $paths = [qw(one two three four)];
my @read = @{ (ref $paths eq 'ARRAY') ? $paths : [] };
is(scalar @read, 4, 'the safe ternary yields every path of an arrayref');

my @bad = eval { @{ (ref $paths eq 'ARRAY') ? @{$paths} : [] } };
like($@, qr/Can't use string \("4"\) as an ARRAY ref/,
	'the old list-in-ternary shape dies on a four-path claim');

done_testing();
