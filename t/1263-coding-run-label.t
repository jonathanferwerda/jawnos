# tests-for: templates/apps/coding_chat.html.ep templates/apps/ide_agent.html.ep public/js/manager/coding.js public/js/manager/ide_agent.js public/js/manager/coding/02_panels.js lib/JawnOS/Domain/Coding.pm perl/help/topics_apps.pl
# covers:    the run number in the chat's title bar (the ledger names a run by
#           it), and the JSON mode the coding model is called with so a long
#           thread is less likely to come back as prose or a cut-off action.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";

my $chat = read_file("$root/templates/apps/coding_chat.html.ep");
like($chat, qr/class="coding_chat_run"/, 'the floating panel has a run label');
like($chat, qr/class="coding_chat_diff"/, 'and a line tally beside it');
my $ide = read_file("$root/templates/apps/ide_agent.html.ep");
like($ide, qr/class="ide_agent_chat_run"/, 'the IDE agent has a run label');
like($ide, qr/class="ide_agent_chat_diff"/, 'and a line tally beside it');

my $coding = read_file("$root/public/js/manager/coding.js");
like($coding, qr/function codingChatRunNumber\b/, 'the label has one helper');
like($coding, qr/\.coding_chat_run, \.ide_agent_chat_run/, 'it paints both surfaces');
like($coding, qr/codingChatRunNumber\(panel, r\.run\)/, 'the queued run sets it');
like($coding, qr/codingChatRunNumber\(panel, r\.run \|\| run\)/, 'and a snapshot keeps it');
like($coding, qr/function codingChatDiffShow\b/, 'the line tally has one helper');
like($coding, qr/\.coding_chat_diff, \.ide_agent_chat_diff/, 'it paints both tallies');
like($coding, qr/codingChatDiffShow\(panel, r\.diff\)/, 'a poll snapshot paints the tally');
like($coding, qr/codingChatDiffShow\(p, r\.diff\)/, 'and a reattach does too');
like($coding, qr/coding_chat_diff_add/, 'the tally shows the added count');
like($coding, qr/coding_chat_diff_del/, 'and the removed count');

my $panels = read_file("$root/public/js/manager/coding/02_panels.js");
like($panels, qr/codingChatRunNumber\(panel, run\)/, 'the poll sets it from the run');
like($panels, qr/diff: f\.coding_diff/, 'the push frame carries the line tally');

my $idejs = read_file("$root/public/js/manager/ide_agent.js");
like($idejs, qr/codingChatRunNumber\(panel, 0\)/, 'switching threads clears it');

my $domain = module_source('lib/JawnOS/Domain/Coding.pm');
like($domain, qr/sub coding_diff_tally\b/, 'the domain counts the worktree diff');
like($domain, qr/diff\s*=>\s*&coding_diff_tally/, 'the run view exposes the line tally');
like($domain, qr/on_delta => \$sink, run => \$id, json => 1/,
	'the coding call asks the provider for JSON');
like($domain, qr/run => \$opt->\{'run'\}, json => 1/,
	'so does a subagent');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/The number in the title bar is the run/, 'the help topic names the label');
like($help, qr/lines added and removed in the thread worktree/, 'and explains the tally beside it');

done_testing();
