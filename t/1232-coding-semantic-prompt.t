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

done_testing();
