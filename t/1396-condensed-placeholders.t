# tests-for: templates/apps/ide_agent.html.ep templates/apps/coding_chat.html.ep templates/notes/notes.html.ep templates/apps/help.html.ep templates/apps/pen.html.ep public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js public/js/manager/pen.js t/1396-condensed-placeholders.t
# covers:    The compose boxes' placeholders carry one short clause, not a
#            sentence with its instructions folded in: the coding agent's
#            input (IDE agent mode and the Coding composer, one shared
#            wording), the Notes note box, the Guide's question box (both
#            the plain and Coding-toggle wordings, template and JS), and
#            Pen's room composer (template and JS fallback). The dropped
#            instruction tails (/compact, @-addressing, Enter/Shift+Enter)
#            live on as hint tooltips. Chat's "Type a message" was already
#            short and is pinned as the shape the others now match.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $ide_agent = read_file("$root/templates/apps/ide_agent.html.ep");
my $coding = read_file("$root/templates/apps/coding_chat.html.ep");
my $notes = read_file("$root/templates/notes/notes.html.ep");
my $help_tpl = read_file("$root/templates/apps/help.html.ep");
my $help_js = read_file("$root/public/js/manager/help.js");
my $help_wiring = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
my $pen_tpl = read_file("$root/templates/apps/pen.html.ep");
my $pen_js = read_file("$root/public/js/manager/pen.js");
my $chat = read_file("$root/templates/mail/conversation.html.ep");

like($ide_agent, qr/placeholder="Tell the coding agent what to change\W+"/,
	'the IDE agent input placeholder is the one short clause');
unlike($ide_agent, qr/placeholder="[^"]*\/compact/, 'and drops the /compact tail from the placeholder');
like($ide_agent, qr/hint="Type \/compact to compact/, 'the tail lives on as the hint instead');
like($coding, qr/placeholder="Tell the coding agent what to change\W+"/,
	'the Coding composer wears the same short clause');
unlike($coding, qr/placeholder="[^"]*\/compact/, 'and drops the /compact tail there too');
like($coding, qr/hint="Type \/compact to compact/, 'its hint carries the command instead');

like($notes, qr/placeholder="<%= &subs::ui\('Write a note\W+'\) %>"/,
	'the Notes box placeholder is just the note');
unlike($notes, qr/placeholder="[^"]*Enter saves/,
	'and drops the key instructions from the placeholder');
like($notes, qr/hint="[^"]*Enter saves, Shift\+Enter makes a line/,
	'which live on as the hint (the Help topic names them too)');

like($help_tpl, qr/placeholder="Ask the guide\W+"/,
	'the Guide question placeholder is the short clause');
unlike($help_tpl, qr/or tell it what you want to do/, 'and drops the second clause');
like($help_js, qr/attr\('placeholder', 'Ask the guide\W+'\)/,
	'the JS reset wears the same short clause');
like($help_wiring, qr/'Tell the coding agent what to change\W+'[\s\S]{0,80}'Ask the guide\W+'/,
	'the Coding toggle swaps between the two short clauses');

like($pen_tpl, qr/&subs::ui\('Message the room\W+'\)/,
	"Pen's room composer placeholder is the short clause");
unlike($pen_tpl, qr/ui\('Message the room[^']*type \@/,
	'and drops the @ tail from the placeholder');
like($pen_tpl, qr/&subs::ui\('Type \@ to call someone'\)/,
	'the @ invite lives on as the hint');
like($pen_js, qr/'Message the room\W+'/,
	'the JS fallback wears the same short clause');
like($pen_js, qr/attr\('hint', hint_text\)/,
	'and sets the @ hint beside it in a room');

like($chat, qr/placeholder="<%= &subs::ui\('Type a message'\) %>"/,
	"Chat's composer placeholder was already the short shape - unchanged");

done_testing();
