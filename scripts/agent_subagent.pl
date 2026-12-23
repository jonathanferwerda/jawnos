#!/usr/bin/perl
# agent_subagent.pl - the model bridge for the spawn_agent MCP tool.
#
#   perl scripts/agent_subagent.pl --request FILE --result FILE
#   perl scripts/agent_subagent.pl --serve
#
# Reads a JSON request { messages:[{role,content}], model?, fallback?,
# thinking?, max_tokens? } and writes a JSON answer
# { ok, text, reasoning?, error? } to FILE. It boots the house
# (perl/Manager.pl with PURPOSE empty, the way a bare script does) and makes one
# model call with the Coding agent's configured model, fallback and thinking
# level; the spawn_agent loop itself and every tool call stay in the MCP server,
# so a subagent shares the parent's one privacy state and placeholder numbering.
#
# --serve is the persistent form: boot the house once, then read one JSON job
# line {"request":FILE,"result":FILE} per turn on stdin and write each answer
# to its result file. The MCP server keeps one bridge for a whole subagent, so
# a turn pays the boot once instead of every turn.
#
# The result goes to FILE rather than stdout so the boot warnings on stderr and
# any house logging cannot corrupt the answer the MCP server parses.
#
# Exit: 0 ok, 1 the call failed (the error is in the result file), 2 usage.
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use FindBin qw($RealBin);

my ($request_path, $result_path, $serve, $help);
GetOptions(
	'request=s' => \$request_path,
	'result=s'  => \$result_path,
	'serve'     => \$serve,
	'help|h'    => \$help,
) or exit 2;
if ($help || (!$serve && (!defined $request_path || !length $request_path
	|| !defined $result_path || !length $result_path))) {
	print STDERR "usage: perl scripts/agent_subagent.pl --request FILE --result FILE | --serve\n";
	exit 2;
}

my $JSON = JSON::PP->new->utf8->canonical;

sub privacy_filter_result {
	my ($value) = @_;
	return $value unless defined $value && !ref $value && length $value;
	my $mod = (defined $ENV{'JAWNOS_PRIVACY_MODULE'} && length $ENV{'JAWNOS_PRIVACY_MODULE'})
		? $ENV{'JAWNOS_PRIVACY_MODULE'} : "$RealBin/../lib/JawnOS/Domain/PrivacyFilter.pm";
	unless (defined &subs::privacy_filter_apply) {
		return '[privacy filter unavailable: output withheld]' unless -f $mod;
		eval { require $mod; 1 } or return '[privacy filter unavailable: output withheld]';
	}
	my $state = eval { subs::privacy_filter_index_state() };
	return '[privacy filter unavailable: output withheld]' unless ref $state eq 'HASH';
	my $out = eval { subs::privacy_filter_apply($state, $value) };
	return defined $out ? $out : '[privacy filter failed: output withheld]';
}

sub emit_result {
	my ($path, $href) = @_;
	my %safe = %$href;
	for my $key (qw(text reasoning error)) {
		next unless defined $safe{$key} && !ref $safe{$key} && length $safe{$key};
		$safe{$key} = privacy_filter_result($safe{$key});
	}
	my $bytes = $JSON->encode(\%safe) . "\n";
	my $tmp = "$path.tmp.$$";
	open(my $fh, '>:raw', $tmp) or return 0;
	my $ok = print $fh $bytes;
	$ok = close($fh) && $ok;
	unless ($ok && rename($tmp, $path)) {
		unlink $tmp;
		return 0;
	}
	return 1;
}

sub check_messages {
	my ($messages) = @_;
	return 'messages must be a non-empty array' unless ref $messages eq 'ARRAY' && @$messages;
	my @out;
	for my $m (@$messages) {
		return 'each message must be an object with role and content'
			unless ref $m eq 'HASH' && defined $m->{role} && !ref $m->{role}
				&& defined $m->{content} && !ref $m->{content};
		push @out, { role => "$m->{role}", content => "$m->{content}" };
	}
	return \@out;
}

sub boot_house {
	my $home = $ENV{'JAWNOS_SUBAGENT_HOME'};
	$home = "$RealBin/.." unless defined $home && length $home && -d $home;
	$home = abs_path($home) if defined $home && length $home;
	my $repo = defined $home && length $home ? $home : abs_path("$RealBin/..");
	chdir($repo) or return (undef, "cannot chdir to $repo: $!");
	$ENV{'PURPOSE'} = '';
	my $booted = eval { require './perl/Manager.pl'; 1 };
	return (undef, 'no house here (perl/Manager.pl did not load): ' . ($@ || 'unknown error'))
		unless $booted;
	my $cfg = eval { subs::coding_conversation_config('coding') };
	$cfg = {} unless ref $cfg eq 'HASH';
	return ($cfg, undef);
}

sub run_turn {
	my ($req_file, $res_file, $cfg, $boot_err) = @_;
	my $fail = sub {
		my ($msg) = @_;
		$msg = 'the model call failed' unless defined $msg && length $msg;
		$msg =~ s/\s+$//;
		emit_result($res_file, { ok => 0, error => $msg });
		return 0;
	};
	open(my $fh, '<:raw', $req_file) or return $fail->("cannot read request: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $req = eval { $JSON->decode(defined $raw ? $raw : '') };
	return $fail->('the request is not a JSON object') unless ref $req eq 'HASH';
	my $messages = check_messages($req->{messages});
	return $fail->($messages) unless ref $messages eq 'ARRAY';
	return $fail->($boot_err) if defined $boot_err && length $boot_err;my $max_tokens = $req->{max_tokens};
	$max_tokens = 24576 unless defined $max_tokens && "$max_tokens" =~ /^\d+$/;
	$max_tokens = 256 if $max_tokens < 256;
	$max_tokens = 32768 if $max_tokens > 32768;

	my $model = defined $req->{model} && length "$req->{model}" ? "$req->{model}" : ($cfg->{'model'} // '');
	if (!length $model) {
		$model = eval { subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' }) } // '';
	}
	$model = eval { subs::setting_grabber({ app => 'mail', setting => 'help_assistant' }) } // ''
		unless length $model;
	return $fail->('no model is configured for the Coding agent') unless length $model;
	$model =~ s/^\s+|\s+$//g;
	# A caller may name the model it is running on by its display label
	# ("DeepSeek V4.1 Flash 1214 · $0.30/$1.20") or a bare name; the house
	# catalogue turns that into a callable provider:model id.
	my $resolved = eval { subs::ai_model_resolve_name($model) };
	$model = $resolved if defined $resolved && length $resolved;
	my $fallback = defined $req->{fallback} && !ref $req->{fallback}
		? "$req->{fallback}" : ($cfg->{'fallback'} // '');
	# A caller names the model it runs on, which can be an exhausted free-trial
	# model or otherwise unreachable. Fall back to the Coding agent's configured
	# model when the request did not name one.
	if (!length $fallback) {
		my $cfg_model = defined $cfg->{'model'} ? "$cfg->{'model'}" : '';
		if (length $cfg_model) {
			my $resolved_cfg = eval { subs::ai_model_resolve_name($cfg_model) };
			$cfg_model = $resolved_cfg if defined $resolved_cfg && length $resolved_cfg;
		}
		$fallback = $cfg_model if length $cfg_model && $cfg_model ne $model;
	}
	my $thinking = $req->{thinking};
	if (!defined $thinking || ref $thinking) {
		$thinking = ($cfg->{'thinking'} && $cfg->{'thinking'} eq 'on')
			? ($cfg->{'thinking_level'} // '') : '';
	}

	# A rate limit clears in seconds, not with a new request. Retry the same call
	# briefly before failing the turn, so a burst of parallel subagents does not
	# lose the work it already did. JAWNOS_SUBAGENT_RETRY_SECONDS overrides the
	# wait for tests (0 retries at once).
	my @retry_waits = (5, 15, 30);
	my $env_wait = $ENV{'JAWNOS_SUBAGENT_RETRY_SECONDS'};
	if (defined $env_wait && $env_wait =~ /^\d+(?:\.\d+)?$/) {
		@retry_waits = ($env_wait) x 3;
	}
	my ($parts, $err, $fatal);
	my $tries = 0;
	while (1) {
		($parts, $err) = (undef, undef);
		$fatal = '';
		($parts, $err) = eval {
			subs::ai_chat_parts_with_fallback(
				$model, $fallback, $messages,
				"$thinking", 'coding_assistant',
				{ json => 1, num_predict => $max_tokens }
			);
		};
		$fatal = $@ if $@;
		my $why = length $fatal ? "$fatal" : (defined $err ? "$err" : '');
		if (length $why && $why =~ /\b(?:too many requests|rate.?limit)\b|\b429\b/i
			&& $tries < scalar(@retry_waits)) {
			my $wait = $retry_waits[$tries++];
			select(undef, undef, undef, $wait) if $wait > 0;
			next;
		}
		last;
	}
	if (length $fatal) {
		my $why = "$fatal";
		$why =~ s/\s+$//;
		return $fail->(length $why ? $why : 'the model call failed');
	}
	return $fail->($err) if defined $err && length $err;
	my $text = eval { subs::ai_parts_text($parts, 'text') };
	$text = '' unless defined $text;
	my $reasoning = eval { subs::ai_parts_text($parts, 'reasoning') };
	my $answer = { ok => 1, text => $text };
	$answer->{reasoning} = $reasoning if defined $reasoning && length $reasoning;
	emit_result($res_file, $answer);
	return 1;
}

if ($serve) {
	my ($cfg, $boot_err) = boot_house();
	$| = 1;
	while (defined(my $line = <STDIN>)) {
		$line =~ s/\r?\n$//;
		next unless length $line;
		my $job = eval { $JSON->decode($line) };
		last unless ref $job eq 'HASH' && defined $job->{'request'} && defined $job->{'result'};
		run_turn("$job->{'request'}", "$job->{'result'}", $cfg, $boot_err);
	}
	exit 0;
}

my ($cfg, $boot_err) = boot_house();
my $ok = run_turn($request_path, $result_path, $cfg, $boot_err);
exit($ok ? 0 : 1);
