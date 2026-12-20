# tests-for: perl/help.pl perl/gb/03_engines_and_tools.pl
# covers:    The Coding agent's semantic rule and the tool's description. A
#            change described in plain words sends the agent to `semantic`
#            before it starts guessing at function names; locate is for a name
#            the agent already has and grep is for a literal. The rule and the
#            tool row must agree, or the model gets two instructions.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';

{
	local *subs::code_index_enabled = sub { 1 };
	my $prompt = help::coding_prompt();
	like($prompt, qr/my first move is semantic, not grep/,
		'a plain-words change sends the agent to semantic first');
	like($prompt, qr/put a Reset number 1\s+position row on his right-click menu/,
		'the rule gives the kind of sentence a person actually writes');
	like($prompt, qr/Use locate for a name you already have, grep for a literal/,
		'and says when locate and grep are the right tool');
	like($prompt, qr/ask it alone; a grep of the/, 'semantic is asked alone, not beside a grep');
	like($prompt, qr/large file -> read with "outline":true/, 'a large file is mapped by its outline first');
	like($prompt, qr/A name is never a grep/, 'a name is never a grep');
	like($prompt, qr/is a signal, not a retry/, 'a zero-match grep is a signal, not a retry');
	like($prompt, qr/best match semantic returns is the answer/, 'the semantic best match is the answer');
	unlike($prompt, qr/cannot name the symbol/,
		'the old "only when you cannot name it" escape hatch is gone');
}

{
	local *subs::code_index_enabled = sub { 0 };
	my $prompt = help::coding_prompt();
	unlike($prompt, qr/my first move is semantic/,
		'with the tool off, the rule and the tool row are both absent');
}

{
	my ($sem) = grep { ($_->{'name'} // '') eq 'semantic' } @gb::coding_tools;
	ok($sem, 'the semantic tool row exists');
	like($sem->{'desc'}, qr/first move for a change described in plain words/,
		'the description says it is a first move, not a last resort');
	unlike($sem->{'desc'}, qr/locate\/help first/,
		'and no longer pushes locate ahead of it');
	like($sem->{'desc'}, qr/Use locate for a name you already have/,
		'it states the same division of labour as the rule');
}

# --- one table, two surfaces -------------------------------------------------
# The error watch used to keep its own %allowed list, which is how a verb the
# watch does not implement kept being advertised. Both prompts now filter the
# one table, and neither offers a verb a worktree conversation refuses.
{
	my $watch = help::coding_propose_prompt();
	like($watch, qr/\{"action":"list"/, 'the watch advertises list');
	like($watch, qr/\{"action":"read"/, 'and read');
	like($watch, qr/\{"action":"write"/, 'and the staged whole-file write');
	unlike($watch, qr/\{"action":"grep"/, 'the watch does not advertise grep');
	unlike($watch, qr/\{"action":"agent"/, 'nor a subagent');
}

{
	local *subs::code_index_enabled = sub { 1 };
	my $prompt = help::coding_prompt();
	unlike($prompt, qr/\{"action":"push"/, 'the conversation does not advertise push');
	unlike($prompt, qr/\{"action":"restart"/, 'nor restart');
	like($prompt, qr/finish by landing/i, 'it still lands the branch it committed');
}

{
	my ($read) = grep { ($_->{'name'} // '') eq 'read' } @gb::coding_tools;
	like($read->{'desc'}, qr/"outline":true/, 'the read tool advertises the outline');
	my ($grep) = grep { ($_->{'name'} // '') eq 'grep' } @gb::coding_tools;
	like($grep->{'desc'}, qr/A name is not a literal/, 'grep says a name is not a literal');
}

{
	require Mojo::JSON;
	foreach my $t ( @gb::coding_tools ) {
		my $ex = eval { Mojo::JSON::decode_json($t->{'example'} // '') };
		is(ref $ex eq 'HASH' ? ($ex->{'action'} // '') : '', $t->{'name'},
			"the $t->{name} example names the same action");
		my $s = ref $t->{'surfaces'} eq 'ARRAY' ? $t->{'surfaces'} : ['coding'];
		ok(scalar(grep { $_ eq 'coding' || $_ eq 'watch' } @$s),
			"$t->{name} names a surface the prompts filter");
	}
}

# --- with the shell, the locator rule still holds --------------------------
{
	local *subs::code_index_enabled = sub { 1 };
	my $off = help::coding_prompt('off', 'write');
	like($off, qr/Sandbox is off: the shell/, 'access off says the shell is yours');
	like($off, qr/a bare-name grep is refused until locate answers/, 'a name grep still bounces there');
	like($off, qr/first grep is refused until locate or semantic has run/, 'and the first grep still waits');
	like($off, qr/Do not use\s+terminal rg\/grep as a way around the bounce/,
		'and the prompt closes the shell-grep bypass');
	unlike($off, qr/a grep is not refused/i, 'the old shell exemption is gone');
	my $sandbox = help::coding_prompt('sandbox', 'write');
	unlike($sandbox, qr/Sandbox is off: the shell/, 'the sandbox prompt keeps the locator rule');
}

done_testing();
