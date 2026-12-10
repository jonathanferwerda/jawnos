# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Domain/Git.pm
# covers:    A peer-Ollama call that fails says which machine and why; what it says about thinking (the level, an explicit no, or nothing) and that a daemon refusing that field still answers. A 200
#            from a peer that is the Gate page (the peer did not accept this
#            machine's key), a JSON `error` from the peer's own Ollama, and an
#            empty answer each used to collapse to "the remote Ollama returned
#            nothing". The peer's route now carries the local daemon's status
#            and reason, and the calls strip a stored panel address (/manager)
#            so the route is not asked for twice.

use strict;
use warnings;
no warnings 'once';   # the peer subs are stubbed through a glob, once each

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
like($misc3,
	qr/my \$tx = shift;.*my \$res = \$tx \? \$tx->res/s,
	'the promise handler dereferences the transaction before reading the response');
like($misc3,
	qr/\$tx->error->\{'message'\}/,
	'and names a transport failure from the transaction');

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

# --- what a call says about thinking -----------------------------------------
# One rule for a local daemon and a peer's: the level when one is set, an
# explicit no when none is and the model thinks, and nothing for a model that
# does not think. No level leaves the daemon's own default, and a reasoning
# model's default is to think.
subs::preload('ai_ollama_think');
ok(subs::provides('ai_ollama_think'), 'the thinking rule is in the domain map');

is( subs::ai_ollama_think('llama3.2', ''),        undef, 'a model that does not think is told nothing' );
is( subs::ai_ollama_think('gpt-oss:20b', ''),         0, 'a thinking model with no level is told no' );
is( subs::ai_ollama_think('gpt-oss:20b', 'max'),   'high', 'max is asked for as high' );
is( subs::ai_ollama_think('gpt-oss:20b', 'low'),    'low', 'low is handed through' );
is( subs::ai_ollama_think('deepseek-v4.1-flash:cloud', undef), 0, 'a cloud reasoning model with no level is told no' );
is( subs::ai_ollama_think('llama3.2', 'high'),     'high', 'a set level is honoured even on an id that does not advertise thinking' );
is( subs::ai_ollama_think(undef, undef),          undef, 'nothing to go on says nothing' );

# --- the peer call carries the rule, and survives a daemon that is not ------
# The peer's own route answers 200 with its daemon's refusal in `error`, so the
# retry has to read the body, not only a 400 status.
our (@SENT, @REPLY);
{
	package FakePeerUA;
	sub new { bless {}, shift }
	sub inactivity_timeout { $_[0] }
	sub post {
		my ($self, $url, $type, $params) = @_;
		push @main::SENT, { url => $url, params => $params };
		my $r = shift @main::REPLY;
		$r ||= [ 200, '{"message":{"content":"ok"}}', { message => { content => 'ok' } } ];
		return FakePeerTX->new($r);
	}
	package FakePeerTX;
	sub new { my ($class, $r) = @_; bless { r => $r }, $class }
	sub result { return FakePeerRes->new($_[0]->{r}) }
	package FakePeerRes;
	sub new { my ($class, $r) = @_; bless { code => $r->[0], body => $r->[1], json => $r->[2] }, $class }
	sub code { $_[0]->{code} }
	sub body { $_[0]->{body} }
	sub json { $_[0]->{json} }
	sub is_success { ($_[0]->{code} || 0) >= 200 && ($_[0]->{code} || 0) < 300 }
	package FakePeerRows;
	sub new { my ($class, $rows) = @_; bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{rows} }
}

subs::preload($_) for qw(ai_chat_raw ai_model_device ai_wire_message ai_thinking_level ai_model_thinks);
local *subs::signatorial_designer = sub { 'me-sig' };
local *subs::db_select            = sub { FakePeerRows->new([ { hostname => 'Table', signatorial => 'table-sig' } ]) };
local *subs::peer_useragent       = sub { (FakePeerUA->new, { manager => 'https://table.example/manager' }) };
local *subs::peer_manager_base    = sub { $_[0] };
local *subs::ai_spend_note        = sub { 1 };
local *subs::ai_key_settings      = sub { () };
local *subs::settings_grabber     = sub { {} };
local *subs::suds_grabber         = sub { '' };

my @msgs = ( { role => 'user', content => 'hi' } );
my ($pbody, $perr) = subs::ai_chat_raw('@Table/gpt-oss:20b', \@msgs, '', 'help_assistant', {});
ok(!defined $perr, 'the peer call answered');
is($pbody->{'message'}{'content'}, 'ok', 'with the peer model\'s words');
is(scalar @SENT, 1, 'one call went out');
ok(exists $SENT[0]{'params'}{'think'} && !$SENT[0]{'params'}{'think'},
	'a thinking model with no level is told no');

@SENT = ();
@REPLY = (
	[ 200,
		'{"error":"the local Ollama did not answer (HTTP 400, gpt-oss:20b): does not support thinking"}',
		{ error => 'the local Ollama did not answer (HTTP 400, gpt-oss:20b): does not support thinking' } ],
	[ 200, '{"message":{"content":"ok without it"}}', { message => { content => 'ok without it' } } ],
);
($pbody, $perr) = subs::ai_chat_raw('@Table/gpt-oss:20b', \@msgs, '', 'help_assistant', {});
ok(!defined $perr, 'a peer daemon that refuses the knob still answers');
is(scalar @SENT, 2, 'the call is retried once');
ok(!exists $SENT[1]{'params'}{'think'}, 'the retry leaves the field out');
is($pbody->{'message'}{'content'}, 'ok without it', 'and the retry\'s words are the answer');

done_testing();
