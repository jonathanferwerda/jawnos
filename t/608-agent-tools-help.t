# tests-for: perl/help/topics_configure.pl docs/agent-tools.md
# covers:    The Configure -> Plat -> QA help topic names Agent tools and the
#            review steps a person must take before anything runs.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

# Docs observe nothing, so the promise the panel makes to a person is carried by
# the help topic, not by prose. This test keys on that topic text. The contract
# it follows is docs/agent-tools.md; the paragraph lives in the Configure topic
# in perl/help/topics_configure.pl (the Plat -> QA card).

my $root = JawnOSTest::root();
require "$root/perl/help.pl";

ok(-e "$root/docs/agent-tools.md", 'the agent-tools contract exists');

my $topic = $help::topic{'configure'};
ok(ref $topic eq 'HASH', 'the Configure topic exists');
ok(ref $topic->{body} eq 'ARRAY', 'the Configure topic has a paragraph list');

my ($agent) = grep { defined && /Agent tools/ } @{ $topic->{body} || [] };
ok(defined $agent, 'the Configure topic has an Agent tools paragraph');
my $text = defined $agent ? $agent : '';

like($text, qr/Agent tools/, 'it names Agent tools');
like($text, qr/proposal/i, 'it explains what a proposal is');
like($text, qr/\bBuild\b/, 'it names the Build step');
like($text, qr/\bApprove\b/, 'it names Approve');
like($text, qr/\bReject\b/, 'it names Reject');
like($text, qr/\bMerge\b/, 'it names Merge');
like($text, qr/\bDisable\b/, 'it names Disable');
like($text, qr/device|machine/i, 'it names the machine choice at merge');
like($text, qr/chosen machine|machine chosen|that machine/i,
	'it names the chosen machine as the builder');
like($text, qr/activates automatically/i,
	'it says a Guide-requested no-code binding or definition activates automatically');
like($text, qr/runs nothing until/i,
	'and a patch, gesture, plan or person-written row waits for Approve and Merge');
like($text, qr/approve\b.*\bmerge/is,
	'it puts both presses - approve, then merge - in order');

done_testing();
