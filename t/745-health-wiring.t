# tests-for: lib/JawnOS/Domain/HealthProjection.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part28.pm perl/help/topics_apps.pl public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js
# covers:    The voice and the Guide read the one Health projection, behind
#            their own privacy doors, and the help topic says so. The block is
#            fed an injected derivation, so this test reads no database.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::HealthProjection;
require JawnOS::Domain::Ai;

my $root = JawnOSTest::root();

# The same fact the window shows: a demanding day with no rest logged.
my $derived = {
	ok           => 1,
	suggest_rest => [ [ 'suggest_rest', 'jon', '2026-12-08' ] ],
	recur        => [],
};

# --- the block is empty unless the caller's own door is open ----------------

is(subs::health_logic_projection_block('voice', {}), '',
	'no allow -> no block');
is(subs::health_logic_projection_block('voice', { allow => 0, derived => $derived }), '',
	'allow false -> no block');
is(subs::health_logic_projection_block('voice',
		{ allow => 1, derived => { ok => 1, suggest_rest => [], recur => [] } }), '',
	'a derivation with no words -> no block');
is(subs::health_logic_projection_block('voice', { allow => 1, derived => { ok => 0 } }), '',
	'a failed derivation -> no block');

# --- the block carries the canonical sentence --------------------------------

my $block = subs::health_logic_projection_block('voice', { allow => 1, derived => $derived });
like($block, qr/\AHEALTH THIS WEEK\b/, 'the block is clearly delimited for the model');
like($block, qr/Rest on 2026-12-08/, 'the block carries the canonical sentence');
like($block, qr/Health window/, 'the block names the window it agrees with');
like($block, qr/do not diagnose/, 'the block tells the model not to diagnose');

my $guide = subs::health_logic_projection_block('guide', { allow => 1, derived => $derived });
is($guide, $block, 'the Guide block is the voice block: one canonical list');

# A supplied derivation is used as-is; a bogus day cannot come from a DB read.
my $injected = subs::health_logic_projection_block('voice', { allow => 1, derived => {
	ok           => 1,
	suggest_rest => [ [ 'suggest_rest', 'jon', '2999-01-01' ] ],
	recur        => [],
} });
like($injected, qr/Rest on 2999-01-01/, 'a supplied derivation is used, not re-derived');

# --- the voice's own word test ----------------------------------------------

ok(subs::_voice_health_interest('I feel tired'), 'a feeling turn is about health');
ok(subs::_voice_health_interest('how did I sleep?'), 'a rest question is about health');
ok(subs::_voice_health_interest('my back hurts'), 'a body turn is about health');
ok(!subs::_voice_health_interest('play music'), 'an ordinary command is not about health');
ok(!subs::_voice_health_interest('remind me at noon'), 'a reminder is not about health');

# --- the wiring and its gates, from the source ------------------------------

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/sub\s+_voice_health_interest\b/, 'the voice health-interest helper is defined');
like($ai, qr/sub\s+_voice_health_surface\b/, 'the voice health-surface helper is defined');
my ($voice_body) = $ai =~ /(sub _voice_brain_turn \{.*?)(?=^sub |\z)/ms;
ok(defined $voice_body && length $voice_body, 'the voice brain body is present');
like($voice_body // '', qr/_voice_health_interest\(\$text\)/, 'the voice brain consults the helper');
like($voice_body // '', qr/padlock_global_locked/, 'the voice brain checks the house padlock');
like($voice_body // '', qr/health_logic_projection_block\(\s*&subs::_voice_health_surface\(\$meta\)/,
	'the voice brain picks its projection surface from the turn origin');

# --- the wrist is the voice's own compact form -------------------------------

is(subs::_voice_health_surface({ chip_id => 'x' }), 'wrist',
	'a watch chip turn reads the wrist projection');
is(subs::_voice_health_surface({ edt => 'watch' }), 'wrist',
	'an edt=watch turn reads the wrist projection');
is(subs::_voice_health_surface({}), 'voice',
	'any other spoken turn reads the voice projection');
is(subs::_voice_health_surface(undef), 'voice',
	'a turn with no metadata reads the voice projection');

my $guide_src = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
my ($guide_body) = $guide_src =~ /(sub action_34818 \{.*?)(?=^sub |\z)/ms;
ok(defined $guide_body && length $guide_body, 'the Guide turn body is present');
like($guide_body // '', qr/media_unlock_open\(\$c,\s*'health'\)/,
	'the Guide gates on the Health page media padlock');
like($guide_body // '', qr/media_unlock_open\(\$c,\s*'health'\).*?health_logic_projection_block\(\s*\$surface/s,
	'an associate reads the projection for its own surface behind that gate');
unlike($guide_body // '', qr/health_logic_projection_block\(\s*'guide'/,
	'the old hardcoded guide surface is gone');

# --- the peer rail: its own door is the house padlock -----------------------

my $peer_src = read_file("$root/lib/JawnOS/Manager/Part28.pm");
my ($peer_body) = $peer_src =~ /(sub remote_command_run\b.*?)(?=^sub |\z)/ms;
ok(defined $peer_body && length $peer_body, 'the peer command body is present');
like($peer_body // '',
	qr/_voice_health_interest\(\$text\).*?padlock_global_locked.*?health_logic_projection_block\(\s*'peer'/s,
	'the peer block is appended only after a health turn and an unlocked house');

# The panel must send the front window's token, or the server gate never opens.
my $help_js = read_file("$root/public/js/manager/help.js");
like($help_js, qr/\Qw.find('[unlock]')\E/, 'the panel reads the front window unlock token');
like($help_js, qr/\Qctx.unlock =\E/, 'the context carries the unlock token');
my $wire_js = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
like($wire_js, qr{url:\s*'/manager/help/act'}, 'the panel posts to the Guide turn route');
like($wire_js, qr{unlock:\s*\(helpContextNow\(\)\s*\|\|\s*\{\}\)\.unlock},
	'the Guide request forwards the unlock token');

# --- the help topic tells the truth -----------------------------------------

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/the voice and the Guide read the same list/i,
	'the Health help topic names the voice and the Guide');

# --- the loader maps both new names -----------------------------------------

ok(subs::provides('health_logic_projection_block'), 'the projection block is mapped in the domain loader');
ok(subs::provides('_voice_health_interest'), 'the voice health-interest helper is mapped in the domain loader');
ok(subs::provides('_voice_health_surface'), 'the voice health-surface helper is mapped in the domain loader');

done_testing();
