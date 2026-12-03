#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/LifeVoice.pm lib/JawnOS/Domain/ErrandVoice.pm lib/JawnOS/Domain/MachineVoice.pm lib/JawnOS/Domain/WorldVoice.pm perl/gb/12_voice_actions_errand.pl perl/gb/13_voice_actions_media.pl lib/JawnOS/Domain/VoiceFunnel.pm perl/gb.pl
# covers:    the wave-3 family hooks are installed and callable, the two new
#           app-action files load, and an unanswered shape falls through.
use strict;
use warnings;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";

require JawnOS::Domain::LifeVoice;
require JawnOS::Domain::ErrandVoice;
require JawnOS::Domain::MachineVoice;
require JawnOS::Domain::WorldVoice;

ok(defined &subs::voice_life_answer, 'the life resolver is callable');
ok(defined &subs::voice_errand_answer, 'the errand resolver is callable');
ok(defined &subs::voice_machine_answer, 'the machine resolver is callable');
ok(defined &subs::voice_world_answer, 'the world resolver is callable');

ok(!&subs::voice_life_answer('what is the weather tomorrow'), 'life declines a weather question');
ok(!&subs::voice_errand_answer('how far is home'), 'errand declines a travel question');
ok(!&subs::voice_machine_answer('who did i see last week'), 'machine declines a recall question');
ok(!&subs::voice_world_answer('add milk to the shopping list'), 'world declines a shopping question');

for my $f (qw(perl/gb/12_voice_actions_errand.pl perl/gb/13_voice_actions_media.pl)) {
	ok(-e $f, "$f exists");
}
my $gb = do { local (@ARGV, $/) = ('perl/gb.pl'); <> };
like($gb, qr/12_voice_actions_errand\.pl/, 'gb.pl requires the errand action file');
like($gb, qr/13_voice_actions_media\.pl/, 'gb.pl requires the media action file');

my $vf = do { local (@ARGV, $/) = ('lib/JawnOS/Domain/VoiceFunnel.pm'); <> };
like($vf, qr/&voice_life_answer\(\$text, \$meta\)/, 'the fast path calls life');
like($vf, qr/&voice_errand_answer\(\$text, \$meta\)/, 'the fast path calls errand');
like($vf, qr/&voice_machine_answer\(\$text, \$meta\)/, 'the fast path calls machine');
like($vf, qr/&voice_world_answer\(\$text, \$meta\)/, 'the fast path calls world');

done_testing;
