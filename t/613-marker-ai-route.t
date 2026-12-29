# tests-for: lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm
# covers:    Marker's AI edit route: the rows and actions are wired, the action
#            trims the prompt, accepts a data URL or bare base64, clamps the
#            strength, asks exactly one image editing model (the named one,
#            else the first configured) without cascading, and answers either
#            a data-URL image or a sentence the page can show. Text mode asks
#            the named chat model (else the Guide's) for a drawing plan and
#            answers {mode:text, ops}, and /ai/toolkit serves the toolkit.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Util qw(b64_decode);

my $controller_file = "$FindBin::Bin/../lib/JawnOS/Controller/manager_misc13.pm";
my $routes_file     = "$FindBin::Bin/../lib/JawnOS/Routes/manager_misc13.pm";
my $controller = read_file($controller_file);
my $routes     = read_file($routes_file);

# --- the wiring ---------------------------------------------------------------
like($routes,
	qr/\[\s*44850\s*,\s*'post'\s*,\s*'\/manager\/marker\/ai\/edit'\s*,\s*'action_44850'\s*\]/,
	'the route row POSTs /manager/marker/ai/edit to action_44850');
like($controller, qr/^\s*sub\s+action_44850\b/m,
	'the controller defines action_44850');
like($controller, qr/\bai_image_edit\b/,
	'the action calls the image edit backend');
like($controller, qr/\bimage_edit_assistant\b/,
	'and reads the image editing role');

my $index_rows = 0;
for my $file (glob "$FindBin::Bin/../lib/JawnOS/Routes/*.pm") {
	my $src = read_file($file);
	$index_rows += () = $src =~ /\[\s*44850\s*,\s*'[^'\n]*'\s*,\s*'[^'\n]*'\s*,\s*'action_\d+'\s*\]/g;
}
is($index_rows, 1, 'no other route row uses index 44850');

like($routes,
	qr/\[\s*44852\s*,\s*'get'\s*,\s*'\/manager\/marker\/ai\/models'\s*,\s*'action_44852'\s*\]/,
	'the route row GETs /manager/marker/ai/models to action_44852');
like($controller, qr/^\s*sub\s+action_44852\b/m,
	'the controller defines action_44852');
like($controller, qr/\bai_model_catalogue\b/,
	'the model list comes from the shared catalogue');
like($controller, qr/\bai_catalogue_available\b/,
	'and marks which groups the house can reach');
like($controller, qr/\bimage_edit_assistant\b/,
	'and reads the image editing role for the configured model');

my $models_rows = 0;
for my $file (glob "$FindBin::Bin/../lib/JawnOS/Routes/*.pm") {
	my $src = read_file($file);
	$models_rows += () = $src =~ /\[\s*44852\s*,\s*'[^'\n]*'\s*,\s*'[^'\n]*'\s*,\s*'action_\d+'\s*\]/g;
}
is($models_rows, 1, 'no other route row uses index 44852');

like($routes,
	qr/\[\s*44853\s*,\s*'get'\s*,\s*'\/manager\/marker\/ai\/toolkit'\s*,\s*'action_44853'\s*\]/,
	'the route row GETs /manager/marker/ai/toolkit to action_44853');
like($controller, qr/^\s*sub\s+action_44853\b/m, 'the controller defines action_44853');
like($controller, qr/\bmarker_ai_toolkit\b/, 'the toolkit route serves the shared toolkit');
like($controller, qr/\bai_marker_draw\b/, 'and the edit action calls the text drawing backend');

# --- drive the action with a stand-in controller ------------------------------
# A route action is a sub in the Manager package; the controller is not part of
# the harness's core, so load it here and hand it the parameters a browser would
# POST.
require $controller_file;

package RouteTestController {
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

package main;

my $run = sub {
	my (%param) = @_;
	my $c = RouteTestController->new(param => \%param);
	Manager::action_44850($c);
	return $c->{'rendered'};
};

my $run_models = sub {
	my (%param) = @_;
	my $c = RouteTestController->new(param => \%param);
	Manager::action_44852($c);
	return $c->{'rendered'};
};

my $run_toolkit = sub {
	my (%param) = @_;
	my $c = RouteTestController->new(param => \%param);
	Manager::action_44853($c);
	return $c->{'rendered'};
};

{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('edit-model', '') };
	local *subs::ai_image_edit  = sub { return ('PNG', 'image/png', undef) };

	my $got = $run->(prompt => "  \n ", image => 'QUJD');
	is($got->{'ok'}, 0, 'a blank prompt is refused');
	is($got->{'error'}, 'Tell me how the AI should change the drawing.',
		'and the page is told what to do');
}

{
	no warnings 'redefine';
	my %seen;
	local *subs::ai_role_models = sub { return ('edit-model', '') };
	local *subs::ai_image_edit  = sub {
		my ($opt) = @_;
		%seen = %$opt;
		return ('PNG', 'image/png', undef);
	};

	my $got = $run->(prompt => '  make it blue  ', image => 'data:image/png;base64,QUJD');
	is($got->{'ok'}, 1, 'a successful edit answers ok');
	like($got->{'image'}, qr/\Adata:image\/png;base64,/, 'the image is a PNG data URL');
	my ($payload) = $got->{'image'} =~ /\Adata:[^;]+;base64,(.*)\z/s;
	is(b64_decode($payload // ''), 'PNG', 'and it decodes to the model bytes');
	is($got->{'mime'}, 'image/png', 'the mime travels with it');
	is($got->{'model'}, 'edit-model', 'and the model that answered');

	is($seen{'prompt'}, 'make it blue', 'the prompt is trimmed before the call');
	is($seen{'image'}, 'QUJD', 'the data URL prefix is stripped before the call');
	is($seen{'mime'}, 'image/png', 'the data URL mime replaces the default');
	is($seen{'strength'}, 0.65, 'the default strength is 0.65');
}

{
	no warnings 'redefine';
	my @calls;
	local *subs::ai_role_models = sub { return ('primary-model', 'backup-model') };
	local *subs::ai_image_edit  = sub {
		my ($opt) = @_;
		push @calls, $opt->{'model'};
		return (undef, undef, 'primary-model is down');
	};

	my $got = $run->(prompt => 'make it blue', image => 'QUJD');
	is_deeply(\@calls, ['primary-model'],
		'the first configured model is tried exactly once');
	is(scalar(grep { $_ eq 'backup-model' } @calls), 0,
		'the backup model is never called');
	is($got->{'ok'}, 0, 'a failing primary model fails the edit');
	is($got->{'error'}, 'primary-model is down',
		'and the model error is the answer');
}

{
	no warnings 'redefine';
	my @calls;
	local *subs::ai_role_models = sub { return ('primary-model', 'backup-model') };
	local *subs::ai_image_edit  = sub {
		my ($opt) = @_;
		push @calls, $opt->{'model'};
		return ('PNG', 'image/png', undef);
	};

	my $got = $run->(prompt => 'make it blue', image => 'QUJD', model => 'chosen-model');
	is_deeply(\@calls, ['chosen-model'],
		'an explicit model is the only one tried, not the role models');
	is($got->{'ok'}, 1, 'the explicit model answers');
	is($got->{'model'}, 'chosen-model', 'and it is named in the response');
}

{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_image_edit  = sub { die 'the model must not be called' };

	my $got = $run->(prompt => 'make it blue', image => 'QUJD');
	is($got->{'ok'}, 0, 'with no model configured the edit is refused');
	like($got->{'error'}, qr/Image editing/,
		'and the error points at the Image editing setting');
}

# --- text mode: a chat model returns a drawing plan -----------------------------
{
	no warnings 'redefine';
	my %seen;
	local *subs::ai_role_models = sub { return ('guide-model', 'backup-model') };
	local *subs::ai_marker_draw = sub {
		my ($opt) = @_;
		%seen = %$opt;
		return ([ { op => 'stroke', points => [[10,10],[20,20]], tool => 'pencil', colour => '#000000', size => 8, opacity => 1, erase => 0 } ], undef);
	};
	local *subs::ai_image_edit = sub { die 'the image path must not be called in text mode' };
	my $got = $run->(prompt => '  draw a cat  ', mode => 'text', width => 700, height => 500, image => 'data:image/png;base64,QUJD');
	is($got->{'ok'}, 1, 'a drawing plan answers ok');
	is($got->{'mode'}, 'text', 'the answer is marked text mode');
	is(ref $got->{'ops'}, 'ARRAY', 'and carries the operations');
	is(scalar @{ $got->{'ops'} }, 1, 'with the operations returned');
	is($got->{'model'}, 'guide-model', 'the Guide model is the default');
	is($seen{'prompt'}, 'draw a cat', 'the prompt is trimmed');
	is($seen{'model'}, 'guide-model', 'the drawing backend gets the Guide model');
	is($seen{'width'}, 700, 'the target width travels');
	is($seen{'height'}, 500, 'the target height travels');
	is($seen{'image'}, 'QUJD', 'the crop travels as a reference image');
}
{
	no warnings 'redefine';
	my @calls;
	local *subs::ai_role_models = sub { return ('guide-model', '') };
	local *subs::ai_marker_draw = sub {
		my ($opt) = @_;
		push @calls, $opt->{'model'};
		return ([ { op => 'text', x => 5, y => 5, text => 'hi', colour => '#000000', size => 32 } ], undef);
	};
	my $got = $run->(prompt => 'draw', mode => 'text', model => 'opencode:deepseek-flash');
	is_deeply(\@calls, ['opencode:deepseek-flash'], 'an explicit chat model is the only one asked');
	is($got->{'model'}, 'opencode:deepseek-flash', 'and it is named in the answer');
}
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('', 'backup-model') };
	local *subs::ai_marker_draw = sub { die 'the backend must not be called without a model' };
	my $got = $run->(prompt => 'draw a cat', mode => 'text');
	is($got->{'ok'}, 0, 'with no drawing model the text draw is refused');
	like($got->{'error'}, qr/Help guide/, 'and the error points at the Guide model setting');
}
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('guide-model', '') };
	local *subs::ai_marker_draw = sub { return (undef, 'the model did not return a drawing plan') };
	my $got = $run->(prompt => 'draw a cat', mode => 'text');
	is($got->{'ok'}, 0, 'a failed plan fails the draw');
	is($got->{'error'}, 'the model did not return a drawing plan', 'and the model error is the answer');
}
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('guide-model', '') };
	local *subs::ai_marker_draw = sub { die 'the backend must not be called for a blank prompt' };
	my $got = $run->(prompt => "  \n ", mode => 'text');
	is($got->{'ok'}, 0, 'a blank prompt is refused in text mode');
	is($got->{'error'}, 'Describe the picture the AI should draw.', 'and the page is told what to do');
}
{
	no warnings 'redefine';
	my %seen;
	local *subs::ai_role_models = sub { return ('guide-model', '') };
	local *subs::ai_marker_draw = sub {
		my ($opt) = @_;
		%seen = %$opt;
		return ([ { op => 'layer', name => 'sky' }, { op => 'fill', x => 1, y => 1, colour => '#00aaff', tolerance => 32 } ], undef);
	};
	my $got = $run->(prompt => 'blue sky', mode => 'text', previous_ops => '[{"op":"stroke","points":[[1,1],[2,2]]}]');
	is($got->{'ok'}, 1, 'a revision answers ok');
	is($seen{'previous_ops'}, '[{"op":"stroke","points":[[1,1],[2,2]]}]', 'the previous plan is passed to the drawer');
}

# --- the toolkit route serves the shared catalogue ------------------------------
{
	no warnings 'redefine';
	local *subs::marker_ai_toolkit = sub {
		return { version => 1, ops => [ { op => 'stroke', desc => 'x', params => [] } ], limits => { max_ops => 120 } };
	};
	my $got = $run_toolkit->();
	is($got->{'ok'}, 1, 'the toolkit route answers ok');
	is($got->{'toolkit'}->{'version'}, 1, 'and serves the toolkit catalogue');
	is($got->{'toolkit'}->{'ops'}->[0]->{'op'}, 'stroke', 'with its verbs');
}

# --- image mode: a text-to-image model generates, an editing model edits ------
{
	no warnings 'redefine';
	my %seen;
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_model_caps_by_name = sub { return $_[0] eq '@cf/leonardo/phoenix-1.0' ? ('image') : ('chat') };
	local *subs::ai_text_to_image = sub {
		my ($opt) = @_;
		%seen = %$opt;
		return ('PNGGEN', 'image/png', undef);
	};
	local *subs::ai_image_edit = sub { die 'the edit path must not be called for a text-to-image model' };
	my $got = $run->(prompt => '  a red circle  ', mode => 'image', model => '@cf/leonardo/phoenix-1.0');
	is($got->{'ok'}, 1, 'a text-to-image model answers ok');
	is($got->{'kind'}, 'generate', 'and is marked as a generation');
	is($got->{'fit'}, 'contain', 'with the picture fitted rather than stretched');
	is($got->{'model'}, '@cf/leonardo/phoenix-1.0', 'and the model is named');
	like($got->{'image'}, qr/\Adata:image\/png;base64,/, 'the answer is a data URL');
	my ($payload) = ($got->{'image'} // '') =~ /\Adata:[^;]+;base64,(.*)\z/s;
	is(b64_decode($payload // ''), 'PNGGEN', 'decoding to the generated bytes');
	is($seen{'prompt'}, 'a red circle', 'the prompt is trimmed and travels to the generator');
	is($seen{'model'}, '@cf/leonardo/phoenix-1.0', 'and the named model is asked');
}
{
	no warnings 'redefine';
	my @edit_calls;
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_model_caps_by_name = sub { return ('image', 'image-edit') };
	local *subs::ai_text_to_image = sub { die 'the generate path must not be called for an editing model' };
	local *subs::ai_image_edit = sub {
		my ($opt) = @_;
		push @edit_calls, $opt->{'model'};
		return ('PNGEDIT', 'image/png', undef);
	};
	my $got = $run->(prompt => 'make it blue', mode => 'image', model => 'alibaba_subscription:qwen-image-3.0-pro', image => 'QUJD');
	is($got->{'ok'}, 1, 'an edit-capable model answers ok');
	is($got->{'kind'}, undef, 'as an edit, not a generation');
	is($got->{'model'}, 'alibaba_subscription:qwen-image-3.0-pro', 'the model is named');
	is_deeply(\@edit_calls, ['alibaba_subscription:qwen-image-3.0-pro'], 'and the editing backend is asked once');
}
{
	no warnings 'redefine';
	my @calls;
	local *subs::ai_role_models = sub {
		my ($role) = @_;
		return $role eq 'text_to_image_assistant' ? ('@cf/leonardo/phoenix-1.0', '') : ('edit-model', '');
	};
	local *subs::ai_model_caps_by_name = sub { return $_[0] eq '@cf/leonardo/phoenix-1.0' ? ('image') : ('chat') };
	local *subs::ai_text_to_image = sub {
		my ($opt) = @_;
		push @calls, $opt->{'model'};
		return ('PNGGEN', 'image/png', undef);
	};
	local *subs::ai_image_edit = sub { die 'the edit path must not be called for the configured generation model' };
	my $got = $run->(prompt => 'a cat');
	is($got->{'ok'}, 1, 'the house Image generation role is the default model');
	is_deeply(\@calls, ['@cf/leonardo/phoenix-1.0'], 'so the model Pen generates with answers');
}

# --- NSFW content is refused for a model not marked for it --------------------
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('guide-model', '') };
	local *subs::ai_model_nsfw_allowed = sub { return 0 };
	local *subs::ai_marker_draw = sub { die 'the drawing backend must not be called for a non-NSFW model' };
	my $got = $run->(prompt => 'a picture', mode => 'text', nsfw => 1);
	is($got->{'ok'}, 0, 'NSFW text drawing is refused for a model not marked NSFW');
	like($got->{'error'}, qr/not marked for NSFW content/, 'and says why');
}
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_model_caps_by_name = sub { return ('image') };
	local *subs::ai_model_nsfw_allowed = sub { return 0 };
	local *subs::ai_text_to_image = sub { die 'the generator must not be called for a non-NSFW model' };
	my $got = $run->(prompt => 'a picture', mode => 'image', model => '@cf/leonardo/phoenix-1.0', nsfw => 1);
	is($got->{'ok'}, 0, 'NSFW image generation is refused for a filtered model');
	like($got->{'error'}, qr/not marked for NSFW content/, 'and says why');
}
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_model_caps_by_name = sub { return ('image') };
	local *subs::ai_model_nsfw_allowed = sub { return 1 };
	local *subs::ai_text_to_image = sub { return ('PNGNSFW', 'image/png', undef) };
	local *subs::ai_image_edit = sub { die 'the edit path must not be called' };
	my $got = $run->(prompt => 'a picture', mode => 'image', model => 'custom_my_endpoint:my-model', nsfw => 1);
	is($got->{'ok'}, 1, 'an NSFW-marked model is accepted with NSFW ticked');
	is($got->{'kind'}, 'generate', 'and takes the generation path');
}

# --- the model picker's list --------------------------------------------------
# The picker catalogue is cached for hours; these tests must not read or write
# the live cache. Individual blocks below override the key/read/write behaviour.
subs::preload($_) for qw(cache_get cache_set ai_catalogue_signature ai_model_catalogue ai_catalogue_available ai_role_models ai_model_caps_by_name ai_model_nsfw ai_model_nsfw_allowed ai_text_to_image ui rightNow setting_grabber);
{
	local *subs::cache_get = sub { return undef };
	local *subs::cache_set = sub { return 1 };
	local *subs::ai_catalogue_signature = sub { return 'test-sig' };
	local *subs::ai_model_nsfw = sub { return [] };

sub catalogue_sample {
	return [
		{ id => 'openai', label => 'OpenAI', models => [
			{ value => 'openai:gpt-image-1', name => 'gpt-image-1', caps => ['image-edit'], paid => 1 },
			{ value => 'openai:dall-e', name => 'dall-e', caps => ['image-edit'], paid => 1 },
		] },
		{ id => 'google', label => 'Google', models => [
			{ value => 'google:gemini-image', name => 'gemini-image', caps => ['image-edit'], paid => 0 },
		] },
	];
}

{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('openai:gpt-image-1', '') };
	local *subs::ai_model_catalogue = sub { return catalogue_sample() };
	# only OpenAI has a key entered
	local *subs::ai_catalogue_available = sub {
		my ($cat) = @_;
		return [ grep { $_->{'id'} eq 'openai' } @{$cat} ];
	};
	local *subs::ui = sub { return $_[0] };

	my $got = $run_models->();
	is($got->{'ok'}, 1, 'the model list answers ok');
	is($got->{'configured'}, 'openai:gpt-image-1', 'and names the configured model');
	my @groups = @{ $got->{'groups'} || [] };
	is(scalar @groups, 2, 'one group per provider in the catalogue');
	is($groups[0]->{'id'}, 'openai', 'the reachable provider comes first');
	is($groups[0]->{'ready'}, 1, 'and is marked ready');
	is($groups[1]->{'id'}, 'google', 'the provider with no key is still listed');
	is($groups[1]->{'ready'}, 0, 'but marked not ready');
	my ($first) = @{ $groups[0]->{'models'} };
	is($first->{'value'}, 'openai:gpt-image-1', 'the configured model is offered');
	is($first->{'ready'}, 1, 'and marked ready');
	is($first->{'configured'}, 1, 'and marked configured');
	is($first->{'paid'}, 1, 'and marked paid');
	my ($second) = @{ $groups[0]->{'models'} }[1];
	is($second->{'configured'}, 0, 'another model of the same provider is not configured');
	my ($unready) = @{ $groups[1]->{'models'} };
	is($unready->{'ready'}, 0, 'a model under a keyless provider is not ready');
	is($unready->{'paid'}, 0, 'and a free model is not paid');
	unlike($got->{'groups'}->[0]->{'models'}->[0]->{'value'}, qr/key|secret/i,
		'only model values travel, never a key');
}

# A configured model the catalogue does not carry stays visible as its own group.
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('custom:my-model', '') };
	local *subs::ai_model_catalogue = sub { return catalogue_sample() };
	local *subs::ai_catalogue_available = sub {
		my ($cat) = @_;
		return [ grep { $_->{'id'} eq 'openai' } @{$cat} ];
	};
	local *subs::ui = sub { return $_[0] };

	my $got = $run_models->();
	is($got->{'ok'}, 1, 'a custom configured model still answers ok');
	my @groups = @{ $got->{'groups'} || [] };
	is($groups[0]->{'id'}, 'configured', 'the custom model gets its own group first');
	my ($only) = @{ $groups[0]->{'models'} };
	is($only->{'value'}, 'custom:my-model', 'and is offered by its value');
	is($only->{'configured'}, 1, 'marked configured');
	is($only->{'ready'}, 1, 'and ready, since the current setting is what the role uses');
}

# A catalogue that cannot be read answers an empty list, never a 500.
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('openai:gpt-image-1', '') };
	local *subs::ai_model_catalogue = sub { die "catalogue exploded\n" };
	local *subs::ai_catalogue_available = sub { die "availability exploded\n" };
	local *subs::ui = sub { return $_[0] };

	my $got = $run_models->();
	is($got->{'ok'}, 1, 'a catalogue failure still answers ok');
	is($got->{'configured'}, 'openai:gpt-image-1', 'and keeps the configured model');
	my @groups = @{ $got->{'groups'} || [] };
	is(scalar @groups, 1, 'only the configured model group is left');
	is($groups[0]->{'id'}, 'configured', 'which is the configured group');
	is($groups[0]->{'models'}->[0]->{'value'}, 'openai:gpt-image-1', 'naming the configured model');
}

# With nothing configured, no configured group is invented.
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_model_catalogue = sub { return catalogue_sample() };
	local *subs::ai_catalogue_available = sub { return [] };
	local *subs::ui = sub { return $_[0] };

	my $got = $run_models->();
	is($got->{'ok'}, 1, 'with no configured model the list answers ok');
	is($got->{'configured'}, '', 'and names no configured model');
	my @ids = map { $_->{'id'} } @{ $got->{'groups'} || [] };
	is_deeply(\@ids, [qw/openai google/], 'every catalogue group is listed, none invented');
	is(scalar(grep { $_->{'ready'} } @{ $got->{'groups'} || [] }), 0,
		'and with nothing reachable every group is not ready');
}


# A fresh cached catalogue is used without probing; readiness and the configured
# pick are worked out fresh, so a new key or role change takes effect at once.
{
	no warnings 'redefine';
	my $now = &subs::rightNow();
	my (@seen_keys, $written);
	local *subs::ai_role_models = sub { return ('openai:gpt-image-1', '') };
	local *subs::ai_catalogue_signature = sub { return 'sig-cached' };
	local *subs::ai_model_catalogue = sub { die 'a fresh cache must not probe the catalogue' };
	local *subs::ai_catalogue_available = sub {
		my ($cat) = @_;
		return [ grep { $_->{'id'} eq 'openai' } @{$cat} ];
	};
	local *subs::cache_get = sub {
		my ($p) = @_;
		push @seen_keys, $p->{'subcontext'};
		return {
			at => $now,
			ttl => 6 * 60 * 60 * 1000,
			groups => [
				{ id => 'openai', label => 'OpenAI', models => [ { value => 'openai:gpt-image-1', name => 'gpt-image-1', paid => 1 } ] },
				{ id => 'google', label => 'Google', models => [ { value => 'google:gemini-image', name => 'gemini-image', paid => 0 } ] },
			],
		};
	};
	local *subs::cache_set = sub { $written = 1; return 1 };
	local *subs::ui = sub { return $_[0] };

	my $got = $run_models->();
	is_deeply(\@seen_keys, [ 'image-v1|sig-cached', 'v1|sig-cached', 'chat-v1|sig-cached' ],
		'the cached rows are keyed by the catalogue signature, one per catalogue');
	is($got->{'ok'}, 1, 'a cached list answers ok');
	is($got->{'configured'}, 'openai:gpt-image-1', 'the configured model is fresh');
	my @groups = @{ $got->{'groups'} || [] };
	is(scalar @groups, 2, 'both cached groups are returned');
	is($groups[0]->{'ready'}, 1, 'readiness is worked out fresh (OpenAI has a key)');
	is($groups[1]->{'ready'}, 0, 'and the keyless provider stays disabled');
	is($groups[0]->{'models'}->[0]->{'configured'}, 1, 'the configured flag is set fresh');
	ok(!$written, 'a fresh cache is not rewritten');
}

# A miss probes once and caches the groups for six hours, without readiness.
{
	no warnings 'redefine';
	my ($written_key, $written_warranty, $written_data);
	my @written_keys;
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_catalogue_signature = sub { return 'sig-miss' };
	local *subs::ai_model_catalogue = sub { return catalogue_sample() };
	local *subs::ai_catalogue_available = sub { return [] };
	local *subs::cache_get = sub { return undef };
	local *subs::cache_set = sub {
		my ($p, $d) = @_;
		$written_key = $p->{'subcontext'};
		push @written_keys, $written_key;
		$written_warranty = $p->{'warranty'};
		$written_data = $d;
		return 1;
	};
	local *subs::ui = sub { return $_[0] };

	my $got = $run_models->();
	is_deeply(\@written_keys, [ 'image-v1|sig-miss', 'v1|sig-miss', 'chat-v1|sig-miss' ],
		'a miss writes under the catalogue signature, one row per catalogue');
	is($written_warranty, '-6h', 'a non-empty catalogue is kept for six hours');
	is($written_data->{'ttl'}, 6 * 60 * 60 * 1000, 'with a six-hour payload TTL');
	is(scalar @{ $written_data->{'groups'} }, 2, 'both provider groups are cached');
	ok(!exists $written_data->{'groups'}->[0]->{'models'}->[0]->{'ready'},
		'readiness is not cached');
}
}

# --- the image picker lists both catalogues and defaults to Pen's role --------
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub {
		my ($role) = @_;
		return $role eq 'text_to_image_assistant' ? ('@cf/leonardo/phoenix-1.0', '') : ('openai:gpt-image-1', '');
	};
	local *subs::ai_model_catalogue = sub {
		my ($cap) = @_;
		return $cap eq 'image'
			? [
				{ id => 'cloudflare', label => 'Cloudflare Workers AI', models => [
					{ value => '@cf/leonardo/phoenix-1.0', name => 'phoenix', caps => ['image'], paid => 0 },
				] },
				{ id => 'alibaba_subscription', label => 'Alibaba (subscription)', models => [
					{ value => 'alibaba_subscription:qwen-image-3.0-pro', name => 'qwen-image-3.0-pro', caps => ['image'], paid => 1 },
				] },
			]
			: [
				{ id => 'openai', label => 'OpenAI', models => [
					{ value => 'openai:gpt-image-1', name => 'gpt-image-1', caps => ['image-edit'], paid => 1 },
				] },
				{ id => 'alibaba_subscription', label => 'Alibaba (subscription)', models => [
					{ value => 'alibaba_subscription:qwen-image-3.0-pro', name => 'qwen-image-3.0-pro', caps => ['image-edit'], paid => 1 },
				] },
			];
	};
	local *subs::ai_catalogue_available = sub { return [ @{ $_[0] } ] };
	local *subs::cache_get = sub { return undef };
	local *subs::cache_set = sub { return 1 };
	local *subs::ai_model_nsfw = sub { return [] };
	local *subs::ui = sub { return $_[0] };
	my $got = $run_models->();
	is($got->{'ok'}, 1, 'both catalogues answer ok');
	is($got->{'configured'}, '@cf/leonardo/phoenix-1.0', 'the Image generation role model is the configured default');
	my @groups = @{ $got->{'groups'} || [] };
	is(scalar @groups, 3, 'the merged list keeps each provider once');
	is($groups[0]->{'id'}, 'cloudflare', 'the text-to-image Cloudflare group comes first');
	my ($phoenix) = grep { $_->{'value'} eq '@cf/leonardo/phoenix-1.0' } @{ $groups[0]->{'models'} };
	is($phoenix->{'configured'}, 1, 'and its configured model is marked selected');
	is_deeply($phoenix->{'caps'}, ['image'], 'a generation-only model keeps its image cap');
	is($groups[1]->{'id'}, 'alibaba_subscription', 'the model in both catalogues is one row');
	is_deeply([ sort @{ $groups[1]->{'models'}->[0]->{'caps'} } ], [qw(image image-edit)], 'with both caps merged');
	is($groups[2]->{'id'}, 'openai', 'the image-editing catalogue adds its own providers');
	is($groups[2]->{'models'}->[0]->{'value'}, 'openai:gpt-image-1', 'with its editing models');
}

# --- the live NSFW list marks even cached groups on every request -------------
{
	no warnings 'redefine';
	local *subs::ai_role_models = sub {
		my ($role) = @_;
		return $role eq 'text_to_image_assistant' ? ('@cf/leonardo/phoenix-1.0', '') : ('openai:gpt-image-1', '');
	};
	local *subs::ai_catalogue_signature = sub { return 'sig-nsfw' };
	local *subs::ai_model_catalogue = sub { die 'a cached group must not probe the catalogue' };
	local *subs::ai_model_nsfw = sub { return [ '@cf/leonardo/phoenix-1.0' ] };
	local *subs::cache_get = sub {
		return {
			at => &subs::rightNow(), ttl => 6 * 60 * 60 * 1000,
			groups => [
				{ id => 'cloudflare', label => 'Cloudflare Workers AI', models => [
					{ value => '@cf/leonardo/phoenix-1.0', name => 'phoenix', caps => [ 'image' ], paid => 0 },
				] },
			],
		};
	};
	local *subs::cache_set = sub { return 1 };
	local *subs::ai_catalogue_available = sub { return [ @{ $_[0] } ] };
	local *subs::ui = sub { return $_[0] };
	my $got = $run_models->();
	my ($phoenix) = grep { $_->{'value'} eq '@cf/leonardo/phoenix-1.0' } @{ $got->{'groups'}->[0]->{'models'} || [] };
	is_deeply($phoenix->{'caps'}, [ 'image', 'nsfw' ], 'a cached group gains the nsfw cap from the live NSFW list');
}

done_testing();
