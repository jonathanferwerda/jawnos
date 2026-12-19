# tests-for: templates/apps/chat.html.ep templates/mail/message.html.ep public/js/manager/chat.js public/js/manager/chat/03_photos.js public/css/chat.css perl/help/topics_mail.pl
# covers:    Chat's conversation photos expand over the window like the Gallery
#           viewer, close from the X, and page with touch/trackpad swipes, the
#           side buttons and the L/R and arrow keys.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;

my $root = repo_root();
sub source { return read_file("$root/$_[0]"); }

my $chat = source('templates/apps/chat.html.ep');
like($chat, qr/class="chat_photo_viewer"/, 'the Chat window carries the photo viewer');
like($chat, qr/class="chat_photo_close"[^>]*hint="<%= &subs::ui\('Close'\) %>"/, 'with the close control');
like($chat, qr/class="chat_photo_prev"/, 'a previous-photo button');
like($chat, qr/class="chat_photo_next"/, 'a next-photo button');
like($chat, qr/class="chat_photo_stage"><img class="chat_photo_image"/, 'and the stage that draws one photo');
like($chat, qr/class="chat_photo_label"/, 'with a position label');

my $message = source('templates/mail/message.html.ep');
like($message, qr/my \$is_photo = /, 'the bubble recognises an image attachment');
like($message, qr/class="little_thumb<% if \(\$is_photo\) \{ %> chat_photo<% \} %>"/,
	'and marks it for the viewer');
like($message, qr/data-photo-full="<%= \$full_src %>"/,
	'carrying the full-size file rather than the little thumb');
like($message, qr/my \$full_src;/, 'built separately from the bubble thumbnail');
unlike($message, qr/\$full_src = '\/file_open\?thumb=1/, 'the full copy is never the thumbnail URL');

my $css = source('public/css/chat.css');
like($css, qr/\.chat_shell \{\s*position: relative;/,
	'the viewer can cover the whole Chat window');
like($css, qr/\.chat_shell \.chat_photo_viewer \{\s*position: absolute;\s*inset: 0;\s*z-index: 60;/,
	'as an absolute full-window layer');
like($css, qr/\.chat_shell \.chat_photo_close \{\s*position: absolute;\s*top: 8px;\s*right: 8px;/,
	'with the X in the top right corner');
like($css, qr/\.chat_shell \.chat_photo_stage \{[^}]*touch-action: none;/s,
	'and a stage that keeps touch swipes from scrolling');

my $index = source('public/js/manager/chat.js');
like($index, qr/03_photos\.js - the conversation photo viewer/,
	'the Chat split manifest names the photo part');

my $js = source('public/js/manager/chat/03_photos.js');
like($js, qr/\$\(document\)\.on\('click', '\.chat_messages \.chat_photo'/, 'a click on a bubble picture opens the viewer');
like($js, qr/function chatPhotoOpen\(img\)/, 'the opener gathers the conversation photos');
like($js, qr/\.chat_messages \.chat_photo'\)\.get\(\)/, 'only this conversation is paged');
like($js, qr/chatPhotoShow\(win, index \+ direction\)/, 'the next/previous step wraps through them');
like($js, qr/data-photo-full/, 'and uses the full-size copy');
like($js, qr/'click', '\.chat_photo_close'/, 'the X closes it');
like($js, qr/'click', '\.chat_photo_prev'/, 'the left button pages back');
like($js, qr/'click', '\.chat_photo_next'/, 'the right button pages forward');
like($js, qr/key === 'l'/, 'the L key pages back');
like($js, qr/key === 'r'/, 'the R key pages forward');
like($js, qr/key === 'escape'/, 'Escape closes the viewer');
like($js, qr/'wheel', '\.chat_photo_stage'/, 'a trackpad swipe is a horizontal wheel over the stage');
like($js, qr/ev\.deltaX \|\| 0/, 'read from the horizontal delta');
like($js, qr/'touchstart', '\.chat_photo_stage'/, 'a touch swipe starts on the stage');
like($js, qr/'touchend', '\.chat_photo_stage'/, 'and ends in a step');

my $help = source('perl/help/topics_mail.pl');
like($help, qr/opens over the whole Chat window when you click it/, 'the Chat help topic documents the photo viewer');
like($help, qr/the L and R keys and arrow keys move through the conversation/, 'and its swipe, button and key controls');

done_testing();
