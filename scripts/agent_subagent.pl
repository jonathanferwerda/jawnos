#!/usr/bin/perl
# agent_subagent.pl - one model call for the spawn_agent MCP tool.
#
#   perl scripts/agent_subagent.pl --request FILE --result FILE
#
# Reads a JSON request { messages:[{role,content}], model?, fallback?,
# thinking?, max_tokens?, role? } and writes a JSON answer
# { ok, text, reasoning?, error? } to FILE. It boots the house
# (perl/Manager.pl with PURPOSE empty, the way a bare script does) and makes one
# model call with the Coding agent's configured model, fallback and thinking
# level. The MCP server runs this per subagent turn; the spawn_agent loop itself
# and every tool call stay in that server, so a subagent shares the parent's
# one privacy state and placeholder numbering.
#
# The result goes to FILE rather than stdout so the boot warnings on stderr and
# any house logging cannot corrupt the answer the MCP server parses.
#
# Exit: 0 ok, 1 the call failed (the error is in the result file), 2 usage.
use strict;
use warnings;
use utf8;

use Getopt::Long qw(GetOptions);
use JSON::PP ();
use FindBin qw($RealBin);

my ($request_path, $result_path, $help);
GetOptions('request=s' => \$request_path, 'result=s' => \$result_path, 'help|h' => \$help)
	or exit 2;
if ($help || !defined $request_path || !length $request_path
	|| !defined $result_path || !length $result_path) {
	print STDERR "usage: perl scripts/agent_subagent.pl --request FILE --result FILE\n";
	exit 2;
}

my $JSON = JSON::PP->new->utf8->canonical;
my $RESULT_WRITTEN = 0;

sub write_result {
	my ($href) = @_;
	my $bytes = $JSON->encode($href) . "\n";
	my $ok = open(my $fh, '>:raw', $result_path);
	if ($ok) {
		print $fh $bytes;
		close $fh;
		$RESULT_WRITTEN = 1;
	}
	return $ok;
}

sub fail {
	my ($msg) = @_;
	$msg = 'the model call failed' unless defined $msg && length $msg;
	$msg =~ s/\s+$//;
	write_result({ ok => 0, error => $msg });
	exit 1;
}

sub read_request {
	open(my $fh, '<:raw', $request_path) or fail("cannot read request: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $req = eval { $JSON->decode(defined $raw ? $raw : '') };
	fail('the request is not a JSON object') unless ref $req eq 'HASH';
	return $req;
}

sub check_messages {
	my ($messages) = @_;
	fail('messages must be a non-empty array') unless ref $messages eq 'ARRAY' && @$messages;
	my @out;
	for my $m (@$messages) {
		fail('each message must be an object with role and content')
			unless ref $m eq 'HASH' && defined $m->{role} && !ref $m->{role}
				&& defined $m->{content} && !ref $m->{content};
		push @out, { role => "$m->{role}", content => "$m->{content}" };
	}
	return \@out;
}

my $req = read_request();
my $messages = check_messages($req->{messages});
my $max_tokens = $req->{max_tokens};
$max_tokens = 8192 unless defined $max_tokens && "$max_tokens" =~ /^\d+$/;
$max_tokens = 256 if $max_tokens < 256;
$max_tokens = 16384 if $max_tokens > 16384;

use Cwd qw(abs_path);
my $home = $ENV{'JAWNOS_SUBAGENT_HOME'};
$home = "$RealBin/.." unless defined $home && length $home && -d $home;
$home = abs_path($home) if defined $home && length $home;
my $repo = defined $home && length $home ? $home : abs_path("$RealBin/..");
chdir($repo) or fail("cannot chdir to $repo: $!");
$ENV{'PURPOSE'} = '';
my $booted = eval { require './perl/Manager.pl'; 1 };
fail('no house here (perl/Manager.pl did not load): ' . ($@ || 'unknown error'))
	unless $booted;

my $cfg = eval { subs::coding_conversation_config('coding') };
$cfg = {} unless ref $cfg eq 'HASH';
my $model = defined $req->{model} && length "$req->{model}" ? "$req->{model}" : ($cfg->{'model'} // '');
if (!length $model) {
	$model = eval { subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' }) } // '';
}
$model = eval { subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }) } // ''
	unless length $model;
fail('no model is configured for the Coding agent') unless length $model;
my $fallback = defined $req->{fallback} && !ref $req->{fallback}
	? "$req->{fallback}" : ($cfg->{'fallback'} // '');
my $thinking = $req->{thinking};
if (!defined $thinking || ref $thinking) {
	$thinking = ($cfg->{'thinking'} && $cfg->{'thinking'} eq 'on')
		? ($cfg->{'thinking_level'} // '') : '';
}

my ($parts, $err) = eval {
	subs::ai_chat_parts_with_fallback(
		$model, $fallback, $messages,
		"$thinking", 'coding_assistant',
		{ json => 1, num_predict => $max_tokens }
	);
};
if ($@) {
	my $why = "$@";
	$why =~ s/\s+$//;
	fail(length $why ? $why : 'the model call failed');
}
fail($err) if defined $err && length $err;
my $text = eval { subs::ai_parts_text($parts, 'text') };
$text = '' unless defined $text;
my $reasoning = eval { subs::ai_parts_text($parts, 'reasoning') };
my $answer = { ok => 1, text => $text };
$answer->{reasoning} = $reasoning if defined $reasoning && length $reasoning;
write_result($answer);
exit 0;
