# tests-for: public/js/music.js
# covers:    The Music transport's play/pause/stop reads the element that owns
#           the picture (the engine overlay, else #video or the audio element)
#           and reuses the UI's own toggle, so a video pauses and the player
#           cache reports what is actually playing.
use strict;
use warnings;
use Test::More;
use FindBin;

my $js = do {
	local $/;
	open my $fh, '<', "$FindBin::Bin/../public/js/music.js" or die $!;
	<$fh>;
};

like($js, qr/var clock = \(typeof musicVideoClockEl === 'function'\) \? \(musicVideoClockEl\(\) \|\| sound\) : sound;/,
	'the transport reads the picture clock');
like($js, qr/if \(playing === want_play\) \{ return true; \}\s*musicPlayToggleLocal\(\);/,
	'play/pause hand the toggle to the UI path');
like($js, qr/if \(typeof music_video_want_play !== 'undefined'\) \{ music_video_want_play = 0; \}/,
	'stop clears the overlay intent');
like($js, qr/function musicTransportStateLocal\(\) \{[\s\S]*?musicVideoClockEl\(\)[\s\S]*?var native_clock = \(typeof musicNativeVideoClock == 'function'\)[\s\S]*?playing: playing \? 1 : 0/,
	'the state read prefers the native master clock, else the picture clock');

done_testing();
