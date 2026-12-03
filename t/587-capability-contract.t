# tests-for: perl/help.pl lib/JawnOS/Domain/VoiceFunnel.pm scripts/agent_help.pl qa/coding_night/agent-index.md
# covers:    The tier-3 operator contract: every declared app action becomes a
#           capability with its route, method, parameters, returns, example
#           questions, scope, cost and confirmation; the cross-cutting policy
#           (page, remote_control, web_measure) names real routes or functions;
#           every write carries confirm; remote_control carries the Trusted rung;
#           the scoped voice prompt appends the block; and the generated index
#           is stable.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

# JawnOSTest loads subroutines.pl, which loads gb.pl and the domain layer. The
# requires below are the same files the app uses; when they are already in
# %INC they are a no-op.
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Domain/VoiceFunnel.pm';
require "$FindBin::Bin/../scripts/agent_help.pl";

# The web-measure functions are AUTOLOADed; preload makes them definable.
&subs::preload($_) for qw(web_measure_extract web_measure_suggest web_measure_candidates);

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };

# ------------------------------------------------------------ app actions
my @acts = @gb::app_actions;
ok(scalar @acts > 0, 'the app-action registry is loaded');

foreach my $a ( @acts ) {
	my $app = $a->{'app'} // '';
	my $do = $a->{'do'} // '';
	my $label = "$app/$do";

	my $contract = help::capability_contract($app);
	my ($cap) = grep {
		($_->{'source'} // '') eq 'app' && ($_->{'do'} // '') eq $do
	} @{ $contract->{'capabilities'} || [] };
	ok($cap, "$label is in capability_contract") or next;

	is($cap->{'kind'}, $a->{'kind'}, "$label keeps its kind");
	is($cap->{'route'}, $a->{'route'}, "$label keeps its route");
	is($cap->{'method'}, lc($a->{'method'} // ''), "$label keeps its method");
	is_deeply($cap->{'params'}, $a->{'params'} || {}, "$label keeps its parameters");
	ok(defined $cap->{'returns'} && length $cap->{'returns'}, "$label says what it returns");
	ok(ref $cap->{'answers'} eq 'ARRAY' && @{ $cap->{'answers'} } >= 2,
		"$label has example questions in the person's words");
	is($cap->{'scope'}, 'local', "$label is a local capability");
	like($cap->{'cost'} // '', qr/^(?:fast|model)$/, "$label has a known cost");
	is($cap->{'confirm'}, (($a->{'kind'} // '') eq 'write' ? 1 : 0),
		"$label confirms exactly when it writes");
	ok(!defined $cap->{'permission'}, "$label needs no peer permission");
	ok($route{ lc($a->{'method'} // '') . ' ' . ($a->{'route'} // '') },
		"$label declares a route the server dispatches");

	my $lines = help::capability_lines($app);
	ok(index($lines, $do) >= 0, "$label appears in capability_lines");
	if (defined $a->{'route'}) {
		ok(index($lines, $a->{'route'}) >= 0, "$label has its route in the prompt block");
	}
}

# ------------------------------------------------------------ the policy rows
my @policy = help::capability_policy();
ok(scalar @policy >= 5, 'the policy names the cross-cutting capabilities');

my %src_count;
foreach my $p ( @policy ) {
	my $label = ($p->{'source'} // '?') . '/' . ($p->{'name'} // $p->{'function'} // '?');
	$src_count{ $p->{'source'} // '' }++;

	my $real = 0;
	if (defined $p->{'route'}) {
		$real = $route{ lc($p->{'method'} // '') . ' ' . $p->{'route'} } ? 1 : 0;
	}
	if (!$real && defined $p->{'function'}) {
		if (($p->{'source'} // '') eq 'web_measure') {
			$real = defined &{"subs::$p->{'function'}"} ? 1 : 0;
		} elsif (($p->{'source'} // '') eq 'page') {
			$real = grep { ($_->{'name'} // '') eq $p->{'function'} } @gb::guide_tools;
		}
	}

	ok($real, "$label names a real route or function");
	ok(defined $p->{'scope'} && length $p->{'scope'}, "$label names its scope");
	ok(defined $p->{'cost'} && length $p->{'cost'}, "$label names its cost");
	ok(defined $p->{'returns'} && length $p->{'returns'}, "$label says what it returns");
	ok(ref $p->{'answers'} eq 'ARRAY' && @{ $p->{'answers'} } >= 2,
		"$label has example questions");
	ok(defined $p->{'desc'} && length $p->{'desc'}, "$label has a description");
	is($p->{'confirm'}, 1, "$label confirms before it writes")
		if (($p->{'kind'} // '') =~ /write/);
}

is($src_count{'page'}, 1, 'one page capability');
is($src_count{'remote_control'}, 1, 'one remote-control capability');
is($src_count{'web_measure'}, 3, 'all three web-measure functions');

my ($remote) = grep { ($_->{'source'} // '') eq 'remote_control' } @policy;
is($remote->{'permission'}, 'Trusted', 'remote_control carries the Trusted rung');
is($remote->{'scope'}, 'peer', 'remote_control acts on a peer');
ok($route{'post /manager/remote_command/send'}, 'the remote-control route exists');

my ($page) = grep { ($_->{'source'} // '') eq 'page' } @policy;
is($page->{'scope'}, 'local', 'page is local');
is($page->{'cost'}, 'fast', 'page is fast');
is($page->{'confirm'}, 1, 'page asks before fill or press');
ok(-f 'public/js/manager/page_agent.js', 'the page agent it names exists');

# ------------------------------------------------------------ the scoped prompt
my $block = subs::voice_funnel_prompt_block({
	ok => 1, app => 'clock', title => 'Clock', briefing => 'Brief.',
});
like($block, qr/TIER 3 - OPERATOR CONTRACT for clock/,
	'the scoped prompt carries the tier-3 contract');
like($block, qr{/manager/clock/state}, 'the contract names the app route');
like($block, qr/remote_control/, 'the contract names the cross-cutting remote capability');
like($block, qr/permission Trusted/, 'the remote capability carries the Trusted rung');
like($block, qr/APP ACTIONS for clock/, 'the existing app-action block is still there');
unlike($block, qr/APP ACTIONS for market/, 'and no other app is mixed in');
is(help::capability_lines(''), '', 'an unnamed app has no contract block');

# ------------------------------------------------------------ the index
my $i1 = agent_help::index_text();
my $i2 = agent_help::index_text();
is($i1, $i2, 'the repository index is generated deterministically');
like($i1, qr/^## capabilities$/m, 'the index has a capabilities section');
like($i1, qr/\d+ app actions across \d+ app\(s\)/, 'and counts the app actions');

done_testing();
