# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Key.pm perl/Music/08_music_routes.pl templates/apps/video/markup.html.ep public/js/music.js perl/help/topics_apps.pl
# covers:    The Quality picker's whisper models. A chosen model that is not on
#            the machine is offered for download instead of silently falling
#            back; the download is a Minion job with a part file and a status
#            row, and the client selects the model only after it is installed.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
my $tmp = tempdir(CLEANUP => 1);
local $ENV{'JAWNOS_WHISPER_MODELS'} = $tmp;
require "$root/lib/JawnOS/Domain/Ai.pm";
local *subs::cache_get = sub { return undef };

my $spec = subs::whisper_model_spec('base.en-q5_1');
ok(ref $spec eq 'HASH', 'a known model has a spec');
is($spec->{'name'}, 'base.en-q5_1', 'the picker value is the catalog key');
is($spec->{'label'}, 'Fast English', 'with its label');
cmp_ok($spec->{'bytes'}, '>', 0, 'and a download size');
like($spec->{'url'}, qr{ggml-base\.en-q5_1\.bin\z}, 'from the ggml release');
ok(!defined subs::whisper_model_spec('../etc/passwd'), 'an unknown name is refused');

ok(!subs::whisper_model_installed('base.en-q5_1'), 'missing before the download');
write_file("$tmp/ggml-base.en-q5_1.bin", 'x' x 2_000_000);
ok(subs::whisper_model_installed('base.en-q5_1'), 'installed once the file is there');
my $status = subs::whisper_model_status('base.en-q5_1');
is($status->{'installed'}, 1, 'the status says installed');
is($status->{'state'}, 'ready', 'and ready');

unlink("$tmp/ggml-base.en-q5_1.bin");
write_file("$tmp/ggml-base.en-q5_1.bin.part", 'x' x 1_000_000);
$status = subs::whisper_model_status('base.en-q5_1');
is($status->{'installed'}, 0, 'a part file is not installed');
cmp_ok($status->{'got'}, '>=', 1_000_000, 'the status counts the part');
cmp_ok($status->{'percent'}, '>', 0, 'and gives a percent');

# --- the route and the task ---------------------------------------------------
my $route = read_file("$root/perl/Music/08_music_routes.pl");
like($route, qr/\$action eq 'model' \|\| \$action eq 'model_install' \|\| \$action eq 'model_status'/,
	'the subtitle route answers the model actions');
like($route, qr/# The Quality picker's models.*?my \$unlocked = &Manager::media_unlock_open/s,
	'the model branch comes before the file guard');
like($route, qr/whisper_model_install_start\(\$model\)/, 'and queues the install');
like($route, qr/whisper_model_status\(\$model\)/, 'the check reports the model state');

my $key = read_file("$root/lib/JawnOS/Domain/Key.pm");
like($key, qr/whisper_model_install => sub \{ &whisper_model_install_job\(\@_\) \}/,
	'the Minion task is registered');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
for my $name (qw(whisper_model_spec whisper_model_installed whisper_model_status whisper_model_install_start whisper_model_install_job whisper_model_install)) {
	like($loader, qr/\b\Q$name\E\b/, "$name is in the domain loader");
}

# --- the picker and the help --------------------------------------------------
my $markup = read_file("$root/templates/apps/video/markup.html.ep");
like($markup, qr/data-current="<%= \$subtitle_model %>"/, 'the picker carries the saved model');

my $js = read_file("$root/public/js/music.js");
like($js, qr/jawnosConfirm\(message/, 'a missing model asks to download');
like($js, qr/post\('model_install'/, 'and starts the install');
like($js, qr/musicSubtitlePost\('model_status'/, 'then polls the download');
like($js, qr/select\.attr\('data-current'/, 'the previous choice is kept');
like($js, qr/select\.val\(previous\)\.prop\('disabled', false\)/, 'and restored when declined');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/offers to download it when you choose it/, 'the help explains the download offer');

done_testing();
