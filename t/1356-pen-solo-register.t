# tests-for: lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Sent.pm public/js/manager/persona_editor.js perl/help/topics_apps.pl docs/personality-roadmap.md
# covers:    Solo Pen speaks on its own one-to-one register. A private Pen chat
#           carries the `pen_solo` wording (personal assistant, direct, warm,
#           concise) and never the room's multi-speaker line; a room turn keeps
#           `pen` and its anonymous/multi-speaker wording. Both blocks stay
#           inside the 1400-character cap, the solo register fits the normal
#           tail reserve (the core is byte-identical to guide), and the persona
#           preview lists the new surface.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/TheJawn.pm";

my $solo = subs::the_jawn_block('pen_solo', { relation => 'principal' });
my $room = subs::the_jawn_block('pen', { relation => 'anonymous' });

# ---------------------------------------------------------------- solo wording
like($solo, qr/personal assistant/, 'solo Pen is told it is the person\'s own assistant');
like($solo, qr/one to one/, 'and that the conversation is one to one');
like($solo, qr/direct, warm, concise/, 'with the direct, warm, concise delivery');
like($solo, qr/You are speaking with your principal/,
	'the principal relation still rides along');
unlike($solo, qr/multi-speaker|another speaker|one voice/,
	'no room or multi-speaker language reaches a private chat');
unlike($solo, qr/\broom\b/, 'the word room never reaches a solo chat');
cmp_ok(length($solo), '<=', 1400, 'the solo block fits the cap');

# The House charter is not loosened by the new register.
like($solo, qr/Never lie/, 'the charter still forbids lying');
like($solo, qr/Never flatter/, 'and still forbids flattery and dependence');
like($solo, qr/health, money, safety or the law/, 'and still names the high-stakes handoff');

# ---------------------------------------------------------------- room unchanged
like($room, qr/multi-speaker room/, 'a room still gets the multi-speaker register');
like($room, qr/never write another speaker's words/,
	'and still keeps each speaker to its own words');
like($room, qr/Address them only as You/, 'with the anonymous relation line');
unlike($room, qr/personal assistant|one to one/,
	'the solo wording never reaches a room');
cmp_ok(length($room), '<=', 1400, 'the room block still fits the cap');

# ---------------------------------------------------------------- reserve fit
# The solo register fits inside the normal tail reserve, so its core is the same
# bytes every other normal surface speaks from and is not trimmed for it.
my @solo_lines = split /\n/, $solo, -1;
pop @solo_lines;    # pen_solo register
pop @solo_lines;    # relation line
my @guide_lines = split /\n/, subs::the_jawn_block('guide', { relation => 'principal' }), -1;
pop @guide_lines;   # guide register
pop @guide_lines;   # relation line
is(join("\n", @solo_lines), join("\n", @guide_lines),
	'the solo core is byte-identical to the guide core');

my $solo_unknown = subs::the_jawn_block('pen_solo', { relation => 'unknown' });
like($solo_unknown, qr/You do not know who is speaking/,
	'an unknown person gets the guarded unknown relation');
unlike($solo_unknown, qr/Address them only as You/,
	'and never the room anonymous relation');
cmp_ok(length($solo_unknown), '<=', 1400, 'the solo/unknown block fits the cap');

# ---------------------------------------------------------------- the call sites
my $sent = read_file("$root/lib/JawnOS/Domain/Sent.pm");
like($sent, qr/the_jawn_block\('pen_solo',\s*\{ relation => 'principal' \}\)/,
	'the solo system message asks for the one-to-one register');
like($sent, qr/the_jawn_block\('pen',\s*\{ character =>/,
	'a room turn still asks for the multi-speaker register');

# ---------------------------------------------------------------- preview honesty
my $blocks = subs::the_jawn_persona_preview({ name => 'Preview' });
ok(ref $blocks eq 'HASH' && defined $blocks->{'pen_solo'},
	'the persona preview lists the solo Pen surface');
like($blocks->{'pen_solo'} // '', qr/personal assistant/,
	'and shows the solo wording');
cmp_ok(length($blocks->{'pen_solo'} // ''), '<=', 1400, 'inside the cap');

my $editor = read_file("$root/public/js/manager/persona_editor.js");
like($editor, qr/'pen_solo'/, 'the preview panel draws the new surface');
like($editor, qr/Pen, one to one/, 'under a readable label');

done_testing();
