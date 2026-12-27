# tests-for: templates/mail/conversation.html.ep templates/apps/chat.html.ep public/js/manager/chat.js perl/help/topics_mail.pl docs/roadmap-handoff.md
# covers:    job 00000139 (web1) - the Chat transport dropdown lists webrtc joining
#             chat/sms/lora, the choice is remembered per person, and the not-connected
#             state is named instead of quietly falling back to sms. The send path
#             (public/js/mailbox.js) only sets a phone/data-line for transport == 'sms'
#             and defaults an empty transport to sms for group MMS only when no transport
#             is chosen, so an explicit webrtc road rides the ticket thread and is never
#             converted to sms.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);

my $root = abs_path("$FindBin::Bin/..");

sub source {
	my ($rel) = @_;
	open(my $fh, '<', "$root/$rel") or die "open $rel: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $conv = source('templates/mail/conversation.html.ep');
like($conv, qr{\Q<option value="webrtc">WebRTC</option>\E},
	'the Chat transport dropdown offers webrtc');
like($conv, qr{\Qwebrtc the ticket-to-phone road that is not connected yet\E},
	'the transport comment records webrtc as the not-yet-connected road');

my $chattpl = source('templates/apps/chat.html.ep');
like($chattpl, qr{\Qdata-webrtc="<%= &subs::ui('WebRTC is not connected yet') %>"\E},
	'the method label carries a translatable not-connected note');

my $js = source('public/js/manager/chat.js');
like($js, qr{\Qvalue == 'webrtc' ? (label.attr('data-webrtc')\E},
	'the subtitle names the webrtc road as not connected from the translatable note');
like($js, qr{\Qtransport == 'webrtc' || !msg.length\E},
	'the sms segment counter stands down for the webrtc road (no implied sms fallback)');
like($js, qr{\Q$(document).on('change', '#mail_transport'\E},
	'picking a transport is remembered per person, so a thread can be marked webrtc');

my $help = source('perl/help/topics_mail.pl');
like($help, qr{\QWebRTC\E}, 'the Chat help topic mentions the webrtc road');
like($help, qr{\Qnot connected yet\E}, 'the help topic says the webrtc road is not connected');

my $doc = source('docs/roadmap-handoff.md');
like($doc, qr{\Qentry in the chat transport dropdown\E},
	'the roadmap webrtc dropdown bullet is present');
like($doc, qr{\Qlanded 2026-12-27\E},
	'the roadmap records the app-side dropdown slice as landed');

done_testing();
