# tests-for: lib/JawnOS/Controller/box_office_misc.pm
# covers:    A ticket login by the app's own stored pass (project app-ticket) is
#            silent. The desktop shell and the phone re-authenticate on every
#            session lapse; announcing each one greeted the house with a
#            "Your Majesty" card every few minutes on the manager port.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root       = repo_root();
my $controller = read_file("$root/lib/JawnOS/Controller/box_office_misc.pm");

# The ticket login is still the place that announces a pass.
like($controller, qr/notification_sender\(\$d,\$database\)/,
	'the ticket login still announces a presented pass');

# The guard: an app ticket stays quiet wherever it is loaded, and the public
# door (3000) stays quiet as it always was. The voice and the card are both
# inside the same guard, so an auto-relogin can neither speak nor pop a crown.
like($controller,
	qr/unless \(\s*\(\s*\$ticket->\{'project'\}\s*\|\|\s*''\s*\)\s*eq\s*'app-ticket'\s*\|\|\s*\$c->req->url->base->port\s*eq\s*3000\s*\)\s*\{\s*&subs::say_it\(\$ticket->\{'name'\}\);\s*&notification_sender\(\$d,\$database\);\s*\}/,
	'an app-ticket login is silent, and so is the public door (3000)');

# Dropping the project check would bring the every-few-minutes crown back.
unlike($controller, qr/unless \(\$c->req->url->base->port eq 3000\) \{/,
	'the old port-only guard is gone');

done_testing();
