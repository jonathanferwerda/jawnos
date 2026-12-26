# tests-for: public/js/manager/thejawn_companion.js public/js/chunks/assistant.js lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm
# covers:    the bubble recovers a turn that outlived its request (the ledger
#            followup), and the thread keeps its character across the bubble to
#            panel handoff so an app host or a Shuffle slot cannot split it

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Test::More;

use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

my $root = "$FindBin::Bin/..";

my $companion = js_source('public/js/manager/thejawn_companion.js');
like($companion, qr{function thejawnBubbleFollowup}, 'the bubble asks the ledger for a late turn');
like($companion, qr{followup: 1}, 'the followup flag is sent');
like($companion, qr{since: thejawnBubbleSince}, 'the turn stamp rides the first request');
like($companion, qr{timeout: 20000}, 'the request gives up before the watchdog');
like($companion, qr{thejawnBubbleFollowup\(seq, thejawnBubbleSince, thejawnBubbleLastUser\(\), 0\)},
	'an aborted request asks the ledger instead of reporting it lost');
like($companion, qr{context\.character = character}, 'the bubble sends the character it wears');
like($companion, qr{panel\.data\('guide_character', character\)}, 'the panel inherits the bubble character');

my $assistant = read_file("$root/public/js/chunks/assistant.js");
like($assistant, qr{panel\.data\('guide_character'\)}, 'the panel reads the handed character');
like($assistant, qr{ctx\.character = String\(guide_character\)}, 'the panel puts it on the turn context');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($controller, qr{character => \(ref \$context eq 'HASH' \? \$context->\{'character'\} : undef\)},
	'the turn key takes the client character');

my $tmp = tempdir(CLEANUP => 1);
local $ENV{XDG_CONFIG_HOME} = "$tmp/config";
local $ENV{XDG_STATE_HOME} = "$tmp/state";
require JawnOS::Domain::Guide;

is(subs::guide_conversation_key({
	base => 'thejawn_bubble', character => 'froggoli', device => 'd0',
}), 'character:froggoli:device:d0', 'an ambient thread keys by the client character');

is(subs::guide_conversation_key({
	base => 'thejawn_bubble', character => 'Froggoli!', device => 'd0',
}), 'character:froggoli:device:d0', 'the character is normalised');

is(subs::guide_conversation_key({
	base => 'assistant_7', character => 'froggoli', device => 'd0',
}), 'assistant_7', 'a named conversation keeps its name');

done_testing();
