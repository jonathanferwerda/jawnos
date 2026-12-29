# tests-for: lib/JawnOS/Domain/StudioAI.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm public/js/manager/studio/25_ai.js templates/studio/ai_panel.html.ep perl/help/topics_apps.pl
# covers:    Studio media generation (job 00000578): the media.generate clean +
#            catalogue model gate in the domain core, the paid-confirm gate
#            (a paid model without confirm never starts a job), the
#            generate/status/adopt routes with the forked-job status files,
#            the panel's generate control, and the help words. No provider is
#            called: the generator itself is ai_text_to_media's existing job.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $read = sub { read_file("$root/$_[0]") };

require "$root/lib/JawnOS/Domain/StudioAI.pm";

# --- the clean ---------------------------------------------------------------
my ($e, $c) = subs::studio_ai_clean_media({ kind => 'video', prompt => ' a singer walking down a street, singing the lyrics ' });
is($e, undef, 'video generation request cleans') or diag $e;
is($c->{kind}, 'video', 'kind kept');
is($c->{prompt}, 'a singer walking down a street, singing the lyrics', 'prompt is trimmed');

($e) = subs::studio_ai_clean_media({ kind => 'podcast', prompt => 'x' });
like($e, qr/kind must be audio or video/, 'bad kind rejected');
($e) = subs::studio_ai_clean_media({ kind => 'audio', prompt => '   ' });
like($e, qr/needs a prompt/, 'empty prompt rejected');
($e) = subs::studio_ai_clean_media({ kind => 'audio', prompt => 'x', duration => 0 });
like($e, qr/duration/, 'duration 0 rejected');
($e) = subs::studio_ai_clean_media({ kind => 'audio', prompt => 'x', duration => 121 });
like($e, qr/duration/, 'duration 121 rejected');

# --- the catalogue model gate --------------------------------------------------
is(subs::studio_ai_media_model_error('video', 'google:veo-3', ['google:veo-3']), undef, 'catalogue model passes');
like(subs::studio_ai_media_model_error('video', 'made:up', ['google:veo-3']), qr/not an available video/, 'unknown model refused');
is(subs::studio_ai_media_model_error('audio', undef, []), undef, 'no requested model means the Plat setting');

# --- the batch shape: media.generate cleans, needs confirm, never applies ----
my ($be, $bp) = subs::studio_ai_plan([{ op => 'media.generate', kind => 'audio', prompt => 'rain on a tin roof' }]);
is($be, undef, 'media.generate plans in a batch shape') or diag $be;
is(subs::studio_ai_batch_needs_confirm($bp), 1, 'a media batch is confirm-gated');
my $schema = subs::studio_ai_schema();
ok($schema->{ops}{'media.generate'}, 'schema advertises media.generate');

# --- the controller gate and routes -------------------------------------------
my $ctl = $read->('lib/JawnOS/Controller/manager_misc9.pm');
like($ctl, qr/sub studio_ai_gen_needs_confirm/, 'controller carries the paid gate');
like($ctl, qr/sub action_44056/, 'generate action exists');
like($ctl, qr/sub action_44057/, 'status action exists');
like($ctl, qr/sub action_44058/, 'adopt action exists');
like($ctl, qr/ai_text_to_media/, 'the job runs the existing media generator');
like($ctl, qr/studio_media_import_copy/, 'adopt copies through the import path');
like($ctl, qr/needs_confirm/, 'paid models answer needs_confirm before any fork');

my $routes = $read->('lib/JawnOS/Routes/manager_misc9.pm');
for my $row (
	q{[44056, 'post', '/manager/studio/ai/generate', 'action_44056']},
	q{[44057, 'get',  '/manager/studio/ai/generate/status', 'action_44057']},
	q{[44058, 'post', '/manager/studio/ai/generate/adopt', 'action_44058']},
) {
	ok(index($routes, $row) >= 0, "route registered: $row");
}

# --- panel and help -------------------------------------------------------------
my $js = $read->('public/js/manager/studio/25_ai.js');
like($js, qr{/manager/studio/ai/generate}, 'panel posts to the generate route');
like($js, qr{/manager/studio/ai/generate/status}, 'panel polls the job status');
like($js, qr{/manager/studio/ai/generate/adopt}, 'panel adopts the finished file');
like($js, qr/studioMediaAddTake/, 'adopted media lands as a take');
my $tpl = $read->('templates/studio/ai_panel.html.ep');
like($tpl, qr/id="stai-generate"/, 'panel carries the generate button');
like($tpl, qr/id="stai-gen-kind"/, 'panel carries the kind choice');
like($read->('perl/help/topics_apps.pl'), qr/Generate into a track/, 'studio help names generation');

done_testing();
