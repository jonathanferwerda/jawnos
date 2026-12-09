# tests-for: public/js/manager/page_agent.js lib/JawnOS/Domain/CapabilityLang.pm
# covers:    A data-reading shown more than once is not silently read as the
#            first one: a bare repeated name is refused as ambiguous, and a
#            learned reading carries `name#N` so it resolves the exact element.
#            The jawncode page term accepts that ordinal target.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);
require JawnOS::Domain::Loader;

my $js = read_file(repo_root() . '/public/js/manager/page_agent.js');

like($js, qr/function pageAgentReadingOrdinal\(name\)/,
	'a target may carry an ordinal suffix');
like($js, qr/function pageAgentFindReadings\(root, name\)/,
	'the page can count every element with a reading name');
like($js, qr/hits\[ordinal\.n - 1\]/,
	'the ordinal picks the nth match rather than the first');
like($js, qr/return reading \+ '#' \+ \(i \+ 1\);/,
	'a teach drop stores the element\'s ordinal when the name repeats');
like($js, qr/That name is on more than one element/,
	'a bare repeated name is refused instead of guessed');
like($js, qr/ambiguous: true/,
	'and the refusal is reported as ambiguous');

my $compiled = subs::capability_lang_compile(
	'(define-capability (read-week-pace) (words "read the weekly pace")'
	. ' (surfaces :guide) (does (page "read" (target "time.pace.week#2"))))');
ok($compiled->{ok}, 'a page read with an ordinal target compiles')
	or diag explain $compiled->{errors};
is($compiled->{capabilities}[0]{body}[0]{target}, 'time.pace.week#2',
	'and the ordinal survives to the executor');
is($compiled->{capabilities}[0]{effect}, 'read', 'the reading is still a read');

done_testing();
