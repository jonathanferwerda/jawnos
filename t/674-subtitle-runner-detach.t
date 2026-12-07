# tests-for: lib/JawnOS/Domain/Subtitle.pm lib/JawnOS/Domain/Loader.pm
# covers:    The subtitle season runner is detached with a double fork, so the
#            caller (a Manager worker or the CLI) returns at once while the
#            grandchild runs the season in its own session. The intermediate
#            child must exit; the old inverted condition left the caller
#            waiting for the whole season.

use strict;
use warnings;

use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Domain/Subtitle.pm";

is(subs::_music_subtitle_fork_action(0), 'run', 'the grandchild runs the runner');
is(subs::_music_subtitle_fork_action(12345), 'exit', 'the intermediate child exits');
is(subs::_music_subtitle_fork_action(undef), 'fail', 'a failed fork is fatal');

my $src = read_file("$root/lib/JawnOS/Domain/Subtitle.pm");
like($src, qr/POSIX::_exit\(0\) if \$role eq 'exit'/, 'the intermediate child exits before exec');
unlike($src, qr/POSIX::_exit\(0\) unless defined \$grandchild/, 'the inverted condition is gone');
like($src, qr/waitpid\(\$pid, 0\)/, 'the parent waits for the intermediate only');
like($src, qr/sub _music_subtitle_fork_action\(/, 'the fork role is a named helper');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/_music_subtitle_fork_action/, 'the helper is in the domain loader map');

done_testing();
