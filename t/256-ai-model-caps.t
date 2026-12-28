#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Device2.pm
# covers:    which names the Plat panel offers for chat and for Vision - the
#           vision families ai_model_caps_by_name must recognise, so a picture
#           model is offered to the Vision role and a text model is not.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Device2;

sub caps { return join '+', subs::ai_model_caps_by_name($_[0]) }

# Vision-only models have no text answer to prove anything with, so they belong
# in the Vision list alone.
is( caps('moondream'), 'vision', 'moondream is a vision model' );
is( caps('llava:13b'), 'vision', 'llava is a vision model' );
is( caps('qwen2.5-vl-7b'), 'vision', 'a qwen2.5 VL model is a vision model' );
is( caps('deepseek-vl2'), 'vision', 'a -vl name is a vision model' );
is( caps('nemotron-nano-vl'), 'vision', 'even when the family comes first' );
is( caps('granite3.2-vision'), 'vision', 'a plain vision suffix still counts' );

# Models that both chat and see.
is( caps('llama4'), 'chat+vision', 'Llama 4 sees images' );
is( caps('llama-4-scout'), 'chat+vision', 'including the tagged name' );
is( caps('mistral-small3.1'), 'chat+vision', 'Mistral Small 3.1 sees images' );
is( caps('mistral-small-3.2'), 'chat+vision', 'and its dotted name' );
is( caps('phi-4-multimodal'), 'chat+vision', 'Phi-4 multimodal sees images' );
is( caps('gpt-4o'), 'chat+vision', 'gpt-4o still does' );
is( caps('gemma3'), 'chat+vision', 'gemma3 still does' );

# DeepSeek Flash reads images; the pro model does not (both were tested against
# the provider: Flash named the colour, V4 Pro answered "I cannot see the image").
is( caps('deepseek-flash'), 'chat+vision', 'DeepSeek Flash sees images' );
is( caps('deepseek-v4.1-flash:cloud'), 'chat+vision', 'including the Ollama cloud tag' );
is( caps('deepseek-v4-pro'), 'chat', 'DeepSeek V4 Pro does not' );

# Text stays text: the Vision list must not promise sight it does not have.
is( caps('llama-3.3-70b-instruct'), 'chat', 'a text Llama is not offered to Vision' );
is( caps('mistral-small-latest'), 'chat', 'an untagged Mistral Small is not assumed to see' );

# A provider's own capability list outranks the name guess, which is how a cloud
# model called "deepseek-v4.1-flash:cloud" reaches the Vision list.
sub caps_of { return join '+', subs::ai_model_caps(@_) }
is( caps_of('ollama', 'deepseek-v4.1-flash:cloud', { capabilities => [qw(completion thinking vision)] }),
	'chat+vision', 'Ollama says a cloud model sees, so it sees' );
is( caps_of('ollama', 'gemma4:cloud', { capabilities => [qw(completion vision)] }),
	'chat+vision', 'and so does any other vision-capable one' );
is( caps_of('ollama', 'nomic-embed-text', { capabilities => [qw(embedding)] }),
	'other', 'an embedding model is not a chat model' );
is( caps_of('ollama', 'some-text-model', { capabilities => [qw(completion)] }),
	'chat', 'completion alone is chat' );
is( caps_of('ollama', 'mystery-model', {}),
	'chat', 'no capabilities falls back to the name guess' );
is( caps_of('deepseek', 'deepseek-v4-pro', undef),
	'chat', 'a provider list without metadata still guesses by name' );

# Image editing is its own capability, so the Plat Image-editing role is offered
# models that take a picture in and answer with one, never a text-to-image model.
is( caps('gpt-image-1'), 'image+image-edit', 'gpt-image edits and generates' );
is( caps('gemini-2.5-flash-image'), 'image+image-edit', 'Gemini 2.5 Flash Image edits and generates' );
is( caps('flux-kontext'), 'image-edit', 'a Kontext model is an editor, not a generator' );
is( caps('stable-diffusion-xl-img2img'), 'image-edit', 'an img2img name is an editor' );
is( caps('stable-diffusion-xl-base-1.0'), 'image', 'a plain SDXL model only generates' );
is( caps('dall-e-3'), 'image', 'DALL-E still generates' );
is( caps('qwen-image-3.0-pro'), 'image+image-edit', 'Alibaba qwen-image-3.0-pro generates and edits' );
is( caps('wan2.7-image-pro'), 'image', 'wan2.7-image-pro generates images' );
is( caps('wan3.0-video'), 'video-gen', 'wan3.0-video generates video' );
is( caps('happyhorse-1.1-t2v'), 'video-gen', 'happyhorse text-to-video is a video model' );
is( caps('happywan'), 'video-gen', 'happywan is a video model' );
is( caps('qwen-audio-3.0-tts-plus'), 'audio-gen', 'qwen-audio-3.0-tts-plus generates audio' );
is( join('+', subs::ai_model_caps_by_task('Text-to-Image')), 'image', 'the generation task is image' );
is( join('+', subs::ai_model_caps_by_task('Image-to-Image')), 'image-edit', 'the edit task is image-edit' );

# NSFW/adult-content names carry the nsfw cap beside their kind.
is( caps('dolphin3:latest'), 'chat+nsfw', 'a dolphin model is marked nsfw' );
is( caps('llama3-uncensored'), 'chat+nsfw', 'an uncensored name is marked nsfw' );
is( join('+', subs::ai_model_caps('ollama', 'dolphin3', { capabilities => [qw(completion)] })),
	'chat+nsfw', 'a provider capability list keeps the nsfw name cap' );

done_testing();
