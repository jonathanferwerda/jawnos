# tests-for: templates/mail/message.html.ep templates/apps/pen.html.ep lib/JawnOS/Domain/Sent.pm lib/JawnOS/Controller/manager_pen.pm public/js/manager/chat/01_lorawan.js
# covers:    Pen's bubbles and single escaping. A Pen reply is filed as plain
#           words and escaped once by the template (a legacy escaped body is
#           decoded once, its <br> breaks become newlines, a made picture's
#           tag is dropped for the attachments row); the person's own words
#           draw on the right (msg_out) and Pen's/the cast's on the left
#           (msg_in), through the Pen-scoped bubble CSS in the app panel.
#           The message partial is rendered for real, with the direction,
#           picture and wording helpers stubbed.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Template;
use JawnOSTest;
use RepoSource;

my $root = repo_root();

package FakeC;
sub new { my ($class) = @_; return bless { stash => {} }, $class }
sub stash {
	my ($self, $key, $value) = @_;
	$self->{stash}{$key} = $value if defined $value;
	return $self->{stash}{$key};
}
sub session { return 'citizen' }
sub render_to_string { return '' }

package subs;
sub mail_message_incoming {
	my ($m) = @_;
	return 0 if ($m->{'status'} // '') eq 'sent';
	return 1;
}
sub mail_sender_picture { return undef }
sub ui { return $_[0] }
sub lang { return $_[0] }

package main;

my $src = read_file("$root/templates/mail/message.html.ep");
my $mt  = Mojo::Template->new(vars => 1, auto_escape => 1);
my $c   = FakeC->new;

sub render_row {
	my ($m) = @_;
	my $out = $mt->render($src, { m => $m, me => 'me-file', c => $c });
	die $out if !defined $out || ref $out;
	return $out;
}

sub base_row {
	my (%over) = @_;
	return {
		uuid      => 'u1',
		timestamp => '1000',
		decrypted => 'yes',
		status    => 'public',
		contact   => 'pen',
		manager_file => 'Pen',
		body      => '',
		%over,
	};
}

# ---------------------------------------------------------------- plain words:
# markup in a reply is text, escaped exactly once, breaks kept as breaks
{
	my $html = render_row(base_row(
		body => "What's <script>alert(1)</script> & \"quotes\"\nsecond line",
	));
	like($html, qr/class="mailbox_message msg_in"/, 'a Pen reply draws on the left (msg_in)');
	like($html, qr/What&#39;s &lt;script&gt;alert\(1\)&lt;\/script&gt; &amp; &quot;quotes&quot;/,
		'and its words are escaped once');
	unlike($html, qr/&amp;#39;/, 'with no double-escaped apostrophe');
	unlike($html, qr/<script>alert/, 'and no live script tag');
	like($html, qr/&quot;quotes&quot;\nsecond line/, 'and the line break survives as a break');
	unlike($html, qr/&lt;br&gt;/, 'with no literal <br> showing');
}

# ---------------------------------------------------------------- legacy rows:
# an escaped body with <br> breaks and a made picture renders as the words
{
	my $html = render_row(base_row(
		body => 'Evening. What&#39;s on your mind?<br>Use &lt;b&gt;bold&lt;/b&gt;.<br>'
			. '<img src="/x.png" alt="a pond" class="chat-generated-img"/><br>',
	));
	like($html, qr/Evening\. What&#39;s on your mind\?\nUse &lt;b&gt;bold&lt;\/b&gt;\./,
		'a legacy escaped reply shows its words, escaped once, breaks as lines');
	unlike($html, qr/&amp;#39;/, 'and not the entity itself');
	unlike($html, qr/chat-generated-img/, 'and the made picture tag is not in the words');
}

# ---------------------------------------------------------------- my words:
# the person's own line draws on the right, its <br> break as a line
{
	my $html = render_row(base_row(
		uuid => 'u2', status => 'sent', manager_file => 'Me Name',
		body => 'line one<br>line two & <mine>',
	));
	like($html, qr/class="mailbox_message msg_out"/, 'my words draw on the right (msg_out)');
	like($html, qr/line one\nline two &amp; &lt;mine&gt;/, 'with the break kept and the words escaped');
	unlike($html, qr/decode|&lt;br&gt;/, 'and no literal <br> showing');
}

# ---------------------------------------------------------------- the Pen CSS
my $pen = read_file("$root/templates/apps/pen.html.ep");
like($pen, qr/\.wind\[app="pen"\] \.mailbox_message \{ display:block; clear:both;/,
	'each Pen message is its own row');
like($pen, qr/\.wind\[app="pen"\] \.mailbox_message\.msg_out \{ text-align:right;/,
	'my bubble row aligns right');
like($pen, qr/\.wind\[app="pen"\] \.mailbox_message > span \{[^}]*border-radius:18px 18px 18px 5px;/s,
	'the pill is a bubble, flat at the speaker corner');
like($pen, qr/\.wind\[app="pen"\] \.mailbox_message\.msg_out > span \{[^}]*border-radius:18px 18px 5px 18px;/s,
	'mirrored for my side');
like($pen, qr/\.wind\[app="pen"\] \.mailbox_message_contents \{[^}]*white-space:pre-wrap;/s,
	'and breaks inside the words are kept');

# ---------------------------------------------------------------- the store
my $sent = read_file("$root/lib/JawnOS/Domain/Sent.pm");
like($sent, qr/my \$plain_return = \$speaker \? \$prose_text : \$accumulated_text;/,
	'pen_message returns plain words (the template escapes them)');
like($sent, qr/return \(\$plain_return,\$attachments\);/,
	'and returns them to its callers');
unlike($sent, qr/body => \$html,/, 'sense rows are filed plain, not escaped HTML');
like($sent, qr/my \$PEN_ANSWER_VERSION = 'v2';/,
	'and the short answer cache drops its escaped v1 answers');

# ---------------------------------------------------------------- live arrivals
# A message arriving over the socket was dressed for Chat (inline styles
# stripped, chat classes added whose CSS only applies in the chat shell),
# so Pen bubbles lost their fill and border on arrival while reloads kept
# them. Dressing is Chat-only now, and the pill carries its own fill.
like($pen, qr/\.mailbox_message > span \{[^}]*background:var\(--chat-bubble-them/,
	'the pill wears its fill in CSS, not only in the inline style');
like($pen, qr/\.msg_out > span \{[^}]*background:var\(--chat-bubble-me/,
	'and my side wears its own');
my $lorawan = read_file("$root/public/js/manager/chat/01_lorawan.js");
like($lorawan, qr/if \(win\.length && !mailRoot\(win\)\.hasClass\('chat_shell'\)\) \{ return; \}/,
	'chat dressing leaves a non-Chat window (Pen) undressed');

# ---------------------------------------------------------------- headless kink
# A field save whose incoming_data decodes to a non-hash (a bare ops array)
# used to die "Not a HASH reference" (500): the route now empties it.
my $pen_ctl = read_file("$root/lib/JawnOS/Controller/manager_pen.pm");
like($pen_ctl, qr/\$data = \{\} unless ref \$data eq 'HASH';/,
	'a non-hash field payload is emptied, not a 500');

done_testing();
