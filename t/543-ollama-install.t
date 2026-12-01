# tests-for: lib/JawnOS/Domain/Ai2.pm perl/crew.pl lib/JawnOS/Controller/manager_configure4.pm templates/configure/plat_setting_list.html.ep public/js/manager/configure/03_platform_misc.js perl/help/topics_functions.pl
# covers:    Installing a cloud model on every machine that advertises Ollama:
#            the local :cloud alias, the crew pull kind and its fan-out, the
#            panel's Install action, and the guide text.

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

# --- the local alias --------------------------------------------------------
is(subs::ai_ollama_cloud_alias('gemma4:31b'), 'gemma4:31b-cloud',
	'a tagged catalogue id keeps its tag and adds -cloud');
is(subs::ai_ollama_cloud_alias('deepseek-v4.1-flash:1017'),
	'deepseek-v4.1-flash:1017-cloud', 'a dated snapshot keeps its date');
is(subs::ai_ollama_cloud_alias('gemma4'), 'gemma4:cloud',
	'an untagged id gets :cloud');
is(subs::ai_ollama_cloud_alias('gemma4:cloud'), 'gemma4:cloud',
	'a name already in cloud form is left alone');
is(subs::ai_ollama_cloud_alias('gemma4:31b-cloud'), 'gemma4:31b-cloud',
	'and so is a tagged cloud name');
is(subs::ai_ollama_cloud_alias('not a model'), '', 'a name that is not one is refused');
is(subs::ai_ollama_cloud_alias(undef), '', 'and so is a missing name');

# --- the crew kind and its ability test -------------------------------------
my $spec = crew::job_kind('ollama.pull');
ok($spec, 'the ollama.pull kind is registered');
is_deeply($spec->{'needs'}, ['ollama'], 'it needs the Ollama daemon, not one model');
ok(crew::can('ollama.pull', { ollama => 1, tools => {}, cores => 4, load1 => 0 }),
	'a machine with Ollama can run it');
ok(!crew::can('ollama.pull', { ollama => 0, tools => {}, cores => 4, load1 => 0 }),
	'a machine without Ollama cannot');
ok(!crew::can('ollama.pull', { ollama => 1, tools => {}, cores => 2, load1 => 9 }),
	'and a machine already past its light load cap is not chosen');
ok(crew::can('whisper.transcribe', { ollama => 0, tools => { whisper => 1 }, cores => 4, load1 => 0 }),
	'the tool needs still work as before');

# --- the sources ------------------------------------------------------------
my $crew = read_file("$root/perl/crew.pl");
like($crew, qr/'ollama\.pull'\s*=>\s*\{/, 'the registry carries the kind');
like($crew, qr/^sub _job_ollama_pull\b/m, 'a handler runs the pull');
like($crew, qr/_run_capped\([^)]*'pull'/, 'the handler passes pull as its own argv');
like($crew, qr/^sub dispatch_each\b/m, 'the fan-out is its own helper');
like($crew, qr/dispatch_each.*advert_list/s, 'the fan-out visits every advert');
like($crew, qr/dispatch_each.*can\(\$kind/s, 'and keeps only machines that can run the kind');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($controller, qr/\$c->param\('install'\)/, 'the panel action reads an install request');
like($controller, qr/ai_ollama_cloud_alias\(\$model\)/, 'it maps the catalogue id to the local alias');
like($controller, qr/'ollama\.pull'/, 'it names the pull kind');
like($controller, qr/dispatch_each\(\$kind/, 'and fans the pull out to the house');
like($controller, qr/render_in_subprocess/, 'the pull runs off the request worker');

my $template = read_file("$root/templates/configure/plat_setting_list.html.ep");
like($template, qr/id="ollama_cloud_install_note"/, 'the panel has a place for the install result');

my $js = read_file("$root/public/js/manager/configure/03_platform_misc.js");
like($js, qr/function ollamaCloudRow/, 'the row builder exists');
like($js, qr/ollama_cloud_install/, 'each available row carries an Install button');
like($js, qr/install:\s*1/, 'the request asks for an install');
like($js, qr/Installed on /, 'the answer names the machines it reached');

my $help = read_file("$root/perl/help/topics_functions.pl");
like($help, qr/Install pulls the model/, 'the guide explains Install');
like($help, qr/machine that has Ollama/, 'and that it reaches every machine with Ollama');

done_testing();
