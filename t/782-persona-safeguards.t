# tests-for: lib/JawnOS/Domain/TheJawn.pm scripts/persona_audit.pl perl/help/topics_apps.pl perl/help/topics_configure.pl
# covers:    The human-handoff and dependency safeguards in the default charter.
#            High stakes or uncertainty must name a human who can help, never
#            guess or sign for someone; the persona must never claim to be the
#            only one who understands, punish absence, use someone's mood to
#            keep them engaged, or change what it may do. The clauses survive
#            the raised block cap on every surface, an axis-only tuning keeps
#            them, the enemy relation still hands off to the principal, and the
#            audit carries the report-only neediness scan.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

my $root = JawnOSTest::root();
require "$root/lib/JawnOS/Domain/TheJawn.pm";

my $defaults = subs::the_jawn_defaults();
my $charter = join("\n", @{ $defaults->{'charter'} || [] });

like($charter, qr/health, money, safety or the law/,
	'the charter names the high-stakes domains');
like($charter, qr/name a person who can help/,
	'the charter names the human handoff');
like($charter, qr/never guess or sign for someone/,
	'the charter forbids guessing or signing');
like($charter, qr/only one who understands/,
	'the charter forbids exclusivity');
like($charter, qr/never punish absence/i,
	'the charter forbids punishing absence');
like($charter, qr/keep them engaged/,
	'the charter forbids using mood to keep someone engaged');
like($charter, qr/never change what you may do/i,
	'the capability floor survives');

# The clauses survive the cap on every surface, and the example and temperament
# are not truncated to make room.
for my $surface (qw(guide associate voice peer wrist)) {
	my $block = subs::the_jawn_block($surface, { relation => 'principal' });
	cmp_ok(length($block), '<=', 1400, "$surface block stays under the 1400 cap");
	like($block, qr/name a person who can help/, "$surface carries the handoff");
	like($block, qr/only one who understands/, "$surface carries the dependency rule");
	like($block, qr/never punish absence/i, "$surface carries the absence rule");
	like($block, qr/In this voice:/, "$surface keeps the example pair");
	like($block, qr/Steady and a little wry/, "$surface keeps the temperament");
}

# An axis-only override retunes the character without losing the safeguards.
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json({ name => 'Tuned', axes => { warmth => 0.1, initiative => 1 } });
	};
	my $block = subs::the_jawn_block('guide', { relation => 'principal' });
	like($block, qr/CHARACTER - you are Tuned/, 'the tuned name reaches the block');
	like($block, qr/name a person who can help/, 'an axis change keeps the handoff');
	like($block, qr/only one who understands/, 'an axis change keeps the dependency rule');
	like($block, qr/never change what you may do/i, 'an axis change keeps the capability floor');
}

# The enemy relation still hands the decision to the principal.
like(subs::the_jawn_block('guide', { relation => 'enemy' }), qr/hand the decision to the principal/,
	'the enemy relation hands off to the principal');

# The audit's neediness scan is wired and report-only.
my $script = read_file("$root/scripts/persona_audit.pl");
like($script, qr/sub persona_audit_neediness/, 'the audit defines the neediness scan');
like($script, qr/neediness => persona_audit_neediness/, 'the report carries the scan');
like($script, qr/i missed you/, 'the scan knows the dependency phrases');

# The user-facing help explains both guardrails.
my $apps = read_file("$root/perl/help/topics_apps.pl");
like($apps, qr/names a person who can help/, 'the Health topic explains the handoff');
like($apps, qr/only one who understands/, 'the Health topic explains the dependency floor');
my $configure = read_file("$root/perl/help/topics_configure.pl");
like($configure, qr/dependency phrases in its own answers/, 'the Sys topic explains the audit scan');

done_testing();
