#!/usr/bin/perl
# tests-for: public/js/manager/ide_agent.js
# covers: IDE claims refresh restores the board and nested team scroll positions.

use strict;
use warnings;
use utf8;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $js = read_file("$FindBin::Bin/../public/js/manager/ide_agent.js");
my ($refresh) = $js =~ /function ideClaimsRefresh\(win\)\s*\{(.*?)\n\}\n\nfunction ideClaimsBoot/s;

ok(defined $refresh, 'the claims refresh implementation exists');
like($refresh, qr/success: function \(response\)[\s\S]*var scrollHad[\s\S]*target\.html\(response\.html\)[\s\S]*scrollEl\.scrollTop/,
	'scroll capture and restoration run around the asynchronous HTML replacement');
like($refresh, qr/var scrollHad\s*=\s*\[\{\s*kind:\s*'pane'/s,
	'the refresh captures the Claims pane scroll position before replacing its contents');
like($refresh, qr/\.claim_team_detail, \.claim_team_scroll/,
	'the refresh also captures the team detail overlay and bounded team lists');
like($refresh, qr/claim_team_section_agents[\s\S]*claim_team_section_jobs[\s\S]*claim_team_section_mailbox/,
	'the refresh maps each nested scroller to its named team section');
like($refresh, qr/\.claim_team_section_' \+ scroll\.list \+ ' \.claim_team_scroll/,
	'restored team list offsets are matched by section rather than changing list indexes');
like($refresh, qr/scrollEl\.scrollTop\s*=\s*scroll\.top/,
	'the refresh restores vertical scroll positions after painting the new board');
like($refresh, qr/scrollEl\.scrollLeft\s*=\s*scroll\.left/,
	'the refresh restores horizontal scroll positions after painting the new board');

done_testing();
