# tests-for: perl/crew.pl lib/JawnOS/Controller/manager_configure4.pm public/js/manager/configure/03_platform_misc.js perl/help/topics_functions.pl
# covers:    Uninstalling a cloud model from every machine that holds it: the
#            crew rm kind, the panel's Uninstall action, and the guide text.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
require "$root/perl/crew.pl";

my $spec = crew::job_kind('ollama.rm');
ok($spec, 'the ollama.rm kind is registered');
is_deeply($spec->{'needs'}, ['ollama'], 'it needs the Ollama daemon, not one model');
ok(crew::can('ollama.rm', { ollama => 1, tools => {}, cores => 4, load1 => 0 }),
	'a machine with Ollama can run it');
ok(!crew::can('ollama.rm', { ollama => 0, tools => {}, cores => 4, load1 => 0 }),
	'a machine without Ollama cannot');

my $crew = read_file("$root/perl/crew.pl");
like($crew, qr/'ollama\.rm'\s*=>\s*\{/, 'the registry carries the kind');
like($crew, qr/^sub _job_ollama_rm\b/m, 'a handler runs the remove');
like($crew, qr/_run_capped\([^)]*'rm'/, 'the handler passes rm as its own argv');
like($crew, qr/not found\|no such model/, 'a model that is already gone is not a failure');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($controller, qr/\$c->param\('uninstall'\)/, 'the panel action reads an uninstall request');
like($controller, qr/'ollama\.rm'/, 'it dispatches the remove kind');
like($controller, qr/dispatch_each\(\$kind/, 'through the same fan-out as install');

my $js = read_file("$root/public/js/manager/configure/03_platform_misc.js");
like($js, qr/ollama_cloud_uninstall/, 'the installed row carries an Uninstall button');
like($js, qr/uninstall:\s*1/, 'the request asks for an uninstall');
like($js, qr/Removed from /, 'the answer names the machines it reached');

my $help = read_file("$root/perl/help/topics_functions.pl");
like($help, qr/Uninstall removes it from the house/, 'the guide explains Uninstall');

done_testing();
