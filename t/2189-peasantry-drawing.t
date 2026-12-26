# tests-for: public/images/peasantry/board.svg templates/apps/intelligence/claim_board.html.ep templates/ide.html.ep
# covers:    Peasantry S9 (board job 00000308, epic 00000276): the illustrated
#            village-green board drawing - the SVG asset (commons in the
#            centre, fenced plots around the perimeter), the CSS background
#            reference that keeps the token and team cards on top, and the
#            template's board structure.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $asset = "$root/public/images/peasantry/board.svg";
ok(-f $asset, 'the peasantry board drawing exists');
my $svg = -f $asset ? read_file($asset) : '';
ok(length($svg) > 1500, 'the drawing is a non-trivial illustration');
like($svg, qr/^<svg\b[^>]*viewBox="0 0 1200 800"/m, 'the SVG has a 1200x800 viewBox');
like($svg, qr/<title[^>]*>[^<]+<\/title>/, 'the SVG carries a title');
like($svg, qr/<desc[^>]*>[^<]+<\/desc>/, 'the SVG carries a description');
like($svg, qr/id="green"/, 'the centre commons uses the green gradient');
like($svg, qr/id="furrow"/, 'the perimeter plots carry field furrows');
my $plots = () = $svg =~ /fill="url\(#furrow\)"/g;
ok($plots >= 4, "four or more perimeter team plots are drawn ($plots)");
like($svg, qr/commons/i, 'the drawing names the commons');

my $css = read_file("$root/templates/ide.html.ep");
like($css, qr{url\('/images/peasantry/board\.svg'\)}, 'the IDE CSS uses the board drawing as the board background');
like($css, qr/claim_peasantry_board[^\n]*background-image/, 'the background sits on the peasantry board container');
like($css, qr/claim_peasant_token[^\n]*background/, 'the worker tokens keep their own background above the drawing');
like($css, qr/claim_team[^\n]*background/, 'the team cards keep their own background above the drawing');
like($css, qr/claim_team_controls/, 'the add forms are styled on the board');
like($css, qr/claim_team_make_leader/, 'the make-leader button is styled');

my $board = read_file("$root/templates/apps/intelligence/claim_board.html.ep");
like($board, qr/claim_peasantry_board/, 'the template draws the board container');
like($board, qr/claim_peasantry_commons/, 'the commons sits in the centre');
like($board, qr/claim_peasantry_team_slot/, 'the teams sit around the perimeter');
like($board, qr/claim_peasantry_pool/, 'the pool tokens overlay the drawing');

done_testing();
