# tests-for: android/app/src/main/java/com/jawnos/app/JawnNativeWebActivity.java
# covers:    A8.3 live on-device run — the activity's IME InputConnection and hardware Back wiring

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $java = "$root/android/app/src/main/java/com/jawnos/app/JawnNativeWebActivity.java";
ok(-f $java, 'the jawn-web Android host activity is in the app source');

open(my $fh, '<', $java) or die "$java: $!\n";
my $src = do { local $/; <$fh> };
close $fh;

like($src, qr/class\s+PageSurface\s+extends\s+SurfaceView/,
	'the page surface is a SurfaceView subclass');
like($src, qr/onCreateInputConnection\s*\(\s*EditorInfo\s+\w+\s*\)/,
	'the page surface offers an InputConnection to the soft keyboard');
like($src, qr/onCheckIsTextEditor\s*\(\s*\)\s*\{[^}]*return\s+attached\s*&&\s*!contentMode/,
	'the surface is a text editor only while the in-process host is attached');
like($src, qr/extends\s+BaseInputConnection/,
	'the input connection extends BaseInputConnection');
like($src, qr/JawnWebEngine\.imeCommit\(/, 'committed text reaches the native IME bridge');
like($src, qr/JawnWebEngine\.imeBegin\(/, 'composing text starts the native composition');
like($src, qr/JawnWebEngine\.imeUpdate\(/, 'composing text updates the native composition');
like($src, qr/JawnWebEngine\.imeCancel\(/, 'an emptied composition cancels the native composition');
like($src, qr/JawnWebEngine\.imeDelete\(/, 'surrounding deletes reach the native IME bridge');
like($src, qr/JawnWebEngine\.imeSelection\(/, 'selection changes reach the native IME bridge');
like($src, qr/JawnWebEngine\.imeKey\(/, 'key events reach the native IME bridge');
like($src, qr/showSoftKeyboard\s*\(\s*\)[^}]*requestFocus/,
	'showing the keyboard focuses the surface first');
like($src, qr/public\s+void\s+onBackPressed\s*\(\s*\)\s*\{[^}]*applyBack\(\s*\)/s,
	'hardware Back goes through the page Back order');
like($src, qr/Log\.i\(TAG,\s*"resume lifecycle="/,
	'resume logs the lifecycle result for on-device evidence');
like($src, qr/Log\.i\(TAG,\s*"pause lifecycle="/,
	'pause logs the lifecycle result for on-device evidence');

done_testing();
