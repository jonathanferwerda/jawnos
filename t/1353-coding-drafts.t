# tests-for: public/js/manager/coding/03_reload.js public/js/manager/ide_agent.js public/js/manager/coding.js perl/help/topics_apps.pl
# covers:    a coding chat draft is saved while the person types, in IndexedDB,
#            per conversation, so a hard reload (or a desktop view reload) that
#            never fired beforeunload still puts it back; the IDE's inline chat
#            changes threads in one panel, so the key carries the conversation;
#            sending clears it.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

sub source { return read_file("$root/$_[0]"); }
sub js_source {
	my ($rel) = @_;
	my $index = "$root/$rel";
	my @files = -f $index ? ($index) : ();
	(my $dir = $index) =~ s{\.js$}{};
	push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
	return join '', map { read_file($_) } @files;
}

my $coding = js_source('public/js/manager/coding.js');
my $agent  = source('public/js/manager/ide_agent.js');
my $help   = source('perl/help/topics_apps.pl');

# --- the store ---------------------------------------------------------------
like($coding, qr/jawnosIdbOpen\('jawnos_drafts', jawnos_drafts_schema/,
	'the draft store is its own IndexedDB database');
like($coding, qr/createObjectStore\('drafts'\)/,
	'with one object store');
like($coding, qr/function jawnosDraftOpen\(cb\)/, 'one opener, shared by the callers');
like($coding, qr/function jawnosDraftPut\(key, text\)/, 'a writer');
like($coding, qr/function jawnosDraftGet\(key, cb\)/, 'a reader');
like($coding, qr/function jawnosDraftClear\(key\)/, 'and a clearer');
like($coding, qr/7 \* 24 \* 3600 \* 1000/, 'a week old draft is not a draft');
like($coding, qr/typeof jawnosIdbOpen !== 'function'/, 'the store uses the shared opener, with a no-store path');

# --- saved while typing ------------------------------------------------------
like($coding, qr/\$\(document\)\.on\('input\.jawnos_draft', '\.coding_chat_input'/,
	'the composer saves itself as it is typed');
like($coding, qr/jawnos_draft_timers\[key\] = setTimeout/, 'debounced, not one write per key');
like($coding, qr/\}, 400\);/, 'at a short delay');
like($coding, qr/jawnosDraftPut\(key, text\)/, 'into the per-conversation draft');

# --- keyed by conversation, not only by panel -------------------------------
like($coding, qr/function codingChatDraftKey\(panel\)/,
	'the draft key has its own reader');
like($coding, qr/\.attr\('conversation'\)/, 'which reads the conversation');
like($coding, qr/base \+ '\|' \+ conversation/, 'and joins it to the panel key');

# --- restored on the next load ----------------------------------------------
like($coding, qr/function codingChatDraftRestore\(panel\)/,
	'one restore helper fills an empty composer');
like($coding, qr/jawnos_coding_chat_drafts/, 'the beforeunload copy is per conversation too');
like($coding, qr/jawnosDraftGet\(key, function \(text\)/,
	'and the IndexedDB copy is the fallback when beforeunload never ran');
like($coding, qr/codingChatDraftRestore\(panel\);/, 'the floating panel restores on build');
like($agent, qr/codingChatDraftRestore\(panel\)/,
	'the IDE inline chat restores when its thread is selected');

# --- sending clears it -------------------------------------------------------
like($coding, qr/jawnosDraftClear\(codingChatDraftKey\(panel\)\)/,
	'the floating send clears the draft');
like($agent, qr/jawnosDraftClear\(codingChatDraftKey\(panel\)\)/,
	'and the IDE send does too');

# --- the help says so --------------------------------------------------------
like($help, qr/a draft typed into its composer comes back too/,
	'the IDE help names the returning draft');
like($help, qr/A draft typed into the composer is kept in this browser and comes back after a reload/,
	'and the agent topic explains where it is kept');

done_testing();
