# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Domain/Git.pm
# covers:    A peer-Ollama call that fails says which machine and why. A 200
#            from a peer that is the Gate page (the peer did not accept this
#            machine's key), a JSON `error` from the peer's own Ollama, and an
#            empty answer each used to collapse to "the remote Ollama returned
#            nothing". The peer's route now carries the local daemon's status
#            and reason, and the calls strip a stored panel address (/manager)
#            so the route is not asked for twice.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $ai2    = read_file(root() . '/lib/JawnOS/Domain/Ai2.pm');
my $misc3  = read_file(root() . '/lib/JawnOS/Controller/manager_misc3.pm');
my $git    = read_file(root() . '/lib/JawnOS/Domain/Git.pm');

# --- the 200 that is the Gate page -------------------------------------------
# A peer whose key is not accepted answers with the Gate page at HTTP 200. The
# body is HTML, so it parses as no JSON and the call must name the page and the
# machine rather than report an empty model reply.
my $html = "<!DOCTYPE html>\n<html><head><title>Gate</title></head><body>"
	. ('x' x 200) . "</body></html>";
my $msg = subs::ai_peer_reply_error('Table', 200, $html, undef);
like($msg, qr/\bTable\b/, 'the failure names the peer machine');
like($msg, qr/web page/, 'and says the answer was a web page');
like($msg, qr/Gate|app-required/, 'naming the Gate it is');
like($msg, qr/HTTP 200/, 'with the status');
like($msg, qr/\d+ bytes/, 'and how much came back');
unlike($msg, qr/returned nothing/, 'never the old opaque wording');

# --- an empty 200 ------------------------------------------------------------
$msg = subs::ai_peer_reply_error('Table', 200, '', undef);
like($msg, qr/no JSON/, 'an empty answer says it was not JSON');
like($msg, qr/0 bytes/, 'and that nothing came back');
unlike($msg, qr/returned nothing/, 'not the old wording');

# --- a JSON error from the peer's own Ollama --------------------------------
$msg = subs::ai_peer_reply_error('Table', 200, '{"error":"model not found"}', { error => 'model not found' });
like($msg, qr/^Table:/, 'the peer error starts with the machine');
like($msg, qr/model not found/, 'and keeps the daemon\'s own reason');

# --- a 200 with a body but no words -----------------------------------------
$msg = subs::ai_peer_reply_error('Table', 200, '{"done":true}', { done => 1 });
like($msg, qr/no words/, 'a reply with no message or response says so');

# --- a non-2xx answer --------------------------------------------------------
$msg = subs::ai_peer_reply_error('Table', 502, 'bad gateway', undef);
like($msg, qr/HTTP 502/, 'a refused call keeps its status');
like($msg, qr/bad gateway/, 'and its reason');
like($msg, qr/\bTable\b/, 'and its machine');

# --- the peer's route names its own Ollama's refusal -------------------------
like($misc3,
	qr/\$parsed->\{'error'\}/,
	'the ollama_chat route reads the local daemon\'s error field');
like($misc3,
	qr/'the local Ollama did not answer \(' \. join\(', ', \@detail\)/,
	'and says the status and model it tried');
like($misc3,
	qr/\$msg \.= ': ' \. \$why/,
	'and appends that reason');

# --- the calls normalize a stored panel address -----------------------------
like($ai2,
	qr/peer_manager_base\(\$p->\{'manager'\}\)/,
	'the peer chat call normalizes the stored manager');
like($ai2,
	qr/post\(\$base \. '\/manager\/ollama_chat\?signatorial='/,
	'and appends the route once to that base');
like($git,
	qr/peer_manager_base\(\$p->\{'manager'\}\) \. '\/manager\/ollama_models\?signatorial='/,
	'the model-list sync strips it too');

done_testing();
