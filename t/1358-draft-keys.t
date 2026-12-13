# tests-for: public/js/manager/text_history.js public/js/manager/chat.js public/js/mailbox.js
# covers:    one namespace-aware conversation-key walk shared by the Chat and
#            Mailbox composers. The ladder - pass thread, the surface's own
#            step, phone number, person, room - is identical; Chat and Mailbox
#            differ only in their namespace and Mailbox's email-account rung.
#            The `chat:` and `mail:` prefixes are kept exactly, so a draft never
#            crosses surfaces, and every existing key is unchanged.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $store   = source('public/js/manager/text_history.js');
my $chat    = source('public/js/manager/chat.js');
my $mailbox = source('public/js/mailbox.js');

# --- one walk, in the shared store --------------------------------------------
like($store, qr/function jawnosDraftConversationKey\(surface, parts, step\)/,
	'the conversation-key walk lives in the shared store');
like($store, qr/return surface \+ ':' \+ kind \+ ':' \+ value;/,
	'the namespace is the first segment of every key');
unlike($store, qr/['"](?:chat|mail):['"]/, 'the store knows no surface-specific namespace');

# --- both composers supply only their own facts -------------------------------
like($chat, qr/jawnosDraftConversationKey\('chat', \{/,
	'Chat walks the shared ladder in its own namespace');
like($mailbox, qr/jawnosDraftConversationKey\('mail', \{/,
	'Mailbox walks the same ladder in its own namespace');
like($mailbox, qr/\}, function \(section\) \{/, 'only Mailbox adds a step of its own');
like($mailbox, qr/if \(section != 'email'\) \{ return null; \}/,
	'its email rung answers only for the email section');
like($mailbox, qr/return email \? \{ kind: 'email', value: email \} : 'section';/,
	'and files the account there, or falls back to the section itself');

# --- the ladder itself, through both composers --------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
if ($node && -x $node) {
	my $harness = "$FindBin::Bin/lib/draft_keys.js";
	my $out = `$node "$harness" "$root/public/js/manager/text_history.js" "$root/public/js/manager/chat.js" "$root/public/js/mailbox.js" 2>&1`;
	my $status = $? >> 8;
	my @lines = grep { /^(?:not )?ok / } split /\n/, $out;
	ok(scalar @lines >= 15, 'the draft-key harness ran');
	for my $line (@lines) {
		my ($verdict, $name) = $line =~ /^(ok|not ok) (.*)$/;
		ok($verdict eq 'ok', $name);
	}
	is($status, 0, 'the draft-key harness exits clean');
}
else {
	skip 'node is not installed', 21;
}

done_testing();
