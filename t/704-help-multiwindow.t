# tests-for: public/js/manager/help.js public/js/manager/help/01_music_speech.js public/js/manager/help/02_converse_coding_wiring.js templates/apps/help.html.ep public/js/chunks/assistant.js public/js/chunks/assistant/01_conversation.js
# covers:    Each Help window has its own composer. The ask/send/listen path
#            resolves the window that owns the element it was handed
#            (helpWindowFor) instead of the document-global #help_question /
#            #help_ask, so a second Help window cannot read or fill the wrong
#            box. Callbacks that get no element (a transcription, the music
#            push) use helpActiveWindow, which focus/click keep on the window
#            the person is in; the first Help window is the fallback. The ids
#            stay for the first window and for tests, and the template now
#            carries help_question/help_ask classes so the scoped find works in
#            every window. The associate panels already isolate themselves
#            (assistant, assistant_N, app_<app>) and are asserted unchanged.
#            Static only: no browser.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root   = repo_root();
my $base   = read_file("$root/public/js/manager/help.js");
my $speech = read_file("$root/public/js/manager/help/01_music_speech.js");
my $wiring = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
my $tmpl   = read_file("$root/templates/apps/help.html.ep");
my $mgr    = read_file("$root/public/js/chunks/assistant.js");
my $assoc  = read_file("$root/public/js/chunks/assistant/01_conversation.js");
my $js     = join "\n", $base, $speech, $wiring;

# ------------------------------------------------ the window scope helper
like( $base, qr/function helpWindowFor\(el\)/,
	'helpWindowFor(el) is defined in the Help base file' );
my ($scope) = $base =~ /(function helpWindowFor\(el\).*?\n\})/s;
ok( $scope, 'the helpWindowFor body is found' );
like( $scope, qr/\Qclosest('.wind[app="help"]')\E/,
	'it resolves an element to its Help window' );
like( $scope, qr/\$\.contains\(document\.documentElement, helpActiveWindow\[0\]\)/,
	'it drops an active window that has left the document' );
like( $scope, qr/\Q$('.wind[app="help"]').first()\E/,
	'and falls back to the first Help window, not the newest' );

like( $base, qr/var helpActiveWindow = null;/,
	'helpActiveWindow holds the window a no-element callback should use' );
my ($track) = $base =~ /(\$\(document\)\.on\('focusin click', '\.wind\[app="help"\]'.*?\n\}\);)/s;
ok( $track, 'focus and click on a Help window update the active window' );
like( $track, qr/helpActiveWindow = \$\(this\)\.closest\('\.wind\[app="help"]'\)/,
	'the active window is the Help window that was touched' );

# ------------------------------------------------ helpAsk reads its own box
like( $speech, qr/function helpAsk\(el\)/,
	'helpAsk accepts the element (or window) that asked' );
my ($ask) = $speech =~ /(function helpAsk\(el\).*?\n\})/s;
ok( $ask, 'the helpAsk body is found' );
like( $ask, qr/helpWindowFor\(el\)/,
	'it resolves the window from its element' );
like( $ask, qr/\Qwin.find('.help_question')\E/,
	'it reads and clears the window-scoped question input' );
like( $ask, qr/\Qwin.find('#help_model')\E/,
	'it reads the model from the same window' );
unlike( $ask, qr/\$\('#help_question'\)/,
	'the send path no longer reads the document-global question id' );

# The music push, which has no element, uses the active window.
my ($ingest) = $speech =~ /(function helpChatIngest\(text\).*?\n\})/s;
ok( $ingest, 'the helpChatIngest (music push) body is found' );
like( $ingest, qr/helpWindowFor\(\)/,
	'the music push asks for the active Help window' );
like( $ingest, qr/\Qwin.find('.help_question')\E/,
	'and fills that window\'s input' );
like( $ingest, qr/helpAsk\(win\)/,
	'and asks through that window' );

# ------------------------------------------------ listen fills the same window
like( $wiring, qr/function helpListenToggle\(onText, el\)/,
	'helpListenToggle accepts the window to fill' );
my ($listen) = $wiring =~ /(function helpListenToggle\(onText, el\).*?\n\})/s;
ok( $listen, 'the helpListenToggle body is found' );
like( $listen, qr/helpWindowFor\(el\)/,
	'it resolves the window from its element' );
like( $listen, qr/\Qwin.find('.help_question')\E/,
	'the recorder and OEM callbacks fill its input' );
like( $listen, qr/\Qwin.find('.help_ask')\E/,
	'and update its ask button' );
unlike( $listen, qr/\$\('#help_question'\)/,
	'the listen path no longer reads the document-global question id' );
unlike( $listen, qr/\$\('#help_ask'\)/,
	'the listen path no longer updates the document-global ask id' );

# ------------------------------------------------ handlers pass the element
like( $wiring, qr/\$\(document\)\.on\('click', '#help_ask', function \(\) \{ helpAsk\(this\); \}\);/,
	'the ask button passes itself to helpAsk' );
my ($key) = $wiring =~ /(\$\(document\)\.on\('keydown', '#help_question'.*?\n\}\);)/s;
ok( $key, 'the question Enter handler is found' );
like( $key, qr/helpAsk\(this\)/, 'Enter passes the textarea to helpAsk' );
like( $wiring, qr/\$\(document\)\.on\('click', '#help_topics_back', function \(\) \{ helpTopicsBack\(this\); \}\);/,
	'the Topics button passes itself back' );

my ($coding) = $wiring =~ /(\$\(document\)\.on\('change', '#help_coding'.*?\n\}\);)/s;
ok( $coding, 'the coding toggle handler is found' );
like( $coding, qr/helpWindowFor\(this\)\.find\('\.help_question'\)/,
	'the coding toggle rewrites the placeholder in its own window' );
unlike( $coding, qr/\$\('#help_question'\)/,
	'the coding toggle no longer reads the document-global question id' );

# The browse view (topic links and search) also names its window.
like( $base, qr/function helpBody\(topic, search, el\)/,
	'helpBody accepts the window that asked' );
like( $base, qr/\Qwin.find('.help_question')\E/,
	'and writes the data-default into that window\'s input' );
like( $wiring, qr/\QhelpBody($(this).attr('topic'), null, this)\E/,
	'a topic link names its own window' );
like( $wiring, qr/helpBody\(null, q, source\)/,
	'the search box names its own window' );

# ------------------------------------------------ no global send selectors
unlike( $js, qr/\$\('#help_question'\)/,
	'no Help script reads the document-global question id' );
unlike( $js, qr/\$\('#help_ask'\)/,
	'no Help script writes the document-global ask id' );

# ------------------------------------------------ the template keeps both
like( $tmpl, qr/id="help_question"/, 'the composer keeps its id' );
like( $tmpl, qr/id="help_question"[^>]*class="[^"]*\bhelp_question\b/,
	'and carries the help_question class' );
like( $tmpl, qr/id="help_ask"/, 'the ask button keeps its id' );
like( $tmpl, qr/id="help_ask"[^>]*class="[^"]*\bhelp_ask\b/,
	'and carries the help_ask class' );
like( $tmpl, qr/id="help_question".*?data-transcribe-service=/s,
	'the composer still renders its transcription service' );

# ------------------------------------------------ names on the conversation
like( $tmpl, qr/data-character-name="<%= \$help_character_name %>"/,
	'the Help window carries the character name' );
like( $tmpl, qr/data-speaker-name="<%= \$help_speaker_name %>"/,
	'and the speaker name' );
like( $base, qr/help_chat_name/,
	'each Help bubble labels who spoke' );
like( $base, qr/data-speaker-name/,
	'the user label reads the speaker name' );
like( $base, qr/data-character-name/,
	'the guide label reads the character name' );
like( $mgr, qr/function assistantChatWho\(panel, role\)/,
	'the associate resolves the character and speaker names' );
like( $mgr, qr/assistant_person_name/,
	'and reads the speaker name from the panel' );
like( $mgr, qr/thejawn_persona_name/,
	'and the character name from the persona' );
like( $mgr, qr/chat_name/,
	'each associate bubble carries a name label' );

# --------------------------------------- the associates keep their own names
like( $assoc, qr/\Qconversation = 'assistant_' + jawnos_assistant_extra;\E/,
	'each spawned associate still gets assistant_N' );
like( $mgr, qr/\Qvar name = 'app_' + (app || 'window');\E/,
	'an app-scoped associate still gets app_<app>' );
unlike( $wiring, qr/assistant_\d/,
	'the Help window does not renumber an associate' );

done_testing();
