# tests-for: lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Domain/PrivacyFilter.pm docs/privacy-filter.md
# covers:    Text prompts on the direct image, image-edit, video and speech
#            endpoints go through the house privacy filter before the request.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::UserAgent;
use JawnOSTest;

local $ENV{HOME} = sandbox();
delete $ENV{'JAWNOS_PRIVACY_NAMES'};
local $ENV{'JAWNOS_DB_FILE'} = '/nonexistent/jawnos.db';
require "$FindBin::Bin/../lib/JawnOS/Domain/Evaluation.pm";

package PFakeRes2048;
sub new { my ($c, %a) = @_; bless {%a}, $c }
sub is_success { 1 }
sub code { 200 }
sub body { $_[0]{body} }
sub json { {} }
sub headers { bless {}, 'PFakeHdr2048' }
package PFakeHdr2048;
sub header { undef }
package PFakeTx2048;
sub new { my ($c, $res, $err) = @_; bless { res => $res, error => $err }, $c }
sub res { $_[0]{res} }
sub error { $_[0]{error} }
package PFakeUA2048;
our $FAIL2048 = 0;
sub new { bless { payloads => [], fail => $FAIL2048 }, $_[0] }
sub connect_timeout { $_[0] }
sub inactivity_timeout { $_[0] }
sub request_timeout { $_[0] }
sub post {
	my ($self, $url, @rest) = @_;
	my $payload = ref $rest[-1] eq 'HASH' ? $rest[-1] : {};
	push @{ $self->{payloads} }, { url => $url, payload => $payload };
	return PFakeTx2048->new(PFakeRes2048->new(body => 'PNG'), undef) unless $self->{fail};
	return PFakeTx2048->new(undef, { message => 'stopped' });
}
package main;

no warnings 'redefine';
my $ua;
local *Mojo::UserAgent::new = sub { $ua = PFakeUA2048->new; return $ua; };
local *subs::ai_key_settings = sub { [] };
local *subs::settings_grabber = sub { {
	cloudflare_account => 'acct',
	cloudflare_token   => 'tok',
	google_key         => 'gk',
	text_to_image_assistant => '@cf/test',
} };
local *subs::suds_grabber = sub { undef };
local *subs::note_decrypter = sub { $_[-1] };
local *subs::setting_grabber = sub { '' };

# ---------------------------------------------------------------- speech
{
	my @spec = subs::ai_text_to_speech_spec('openai:tts-1', 'mail jane@example.com now', {});
	is(scalar(@spec), 5, 'a speech spec is returned');
	my $payload = $spec[4];
	unlike($payload->{input}, qr/jane\@example\.com/, 'speech input is filtered');
	like($payload->{input}, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email label');
}

# ---------------------------------------------------------------- text to image
{
	my ($bytes, $mime, $err) = subs::ai_text_to_image({
		model => '@cf/test',
		prompt => 'draw jane@example.com now',
		negative_prompt => 'no jane@example.com',
	});
	is($err, undef, 'the image generation call answered');
	is($bytes, 'PNG', 'the fake picture is returned');
	my $payload = $ua->{payloads}[-1]{payload};
	unlike($payload->{prompt}, qr/jane\@example\.com/, 'the image prompt is filtered');
	unlike($payload->{negative_prompt}, qr/jane\@example\.com/, 'the negative prompt is filtered');
}

# ---------------------------------------------------------------- image edit
{
	$PFakeUA2048::FAIL2048 = 1;
	local *subs::ai_model_provider = sub { 'cloudflare' };
	my (undef, undef, $err) = subs::ai_image_edit({
		model => 'cloudflare:test',
		prompt => 'edit jane@example.com',
		image => 'QUJD',
	});
	ok(defined $err, 'the fake edit call reports the stopped provider');
	my $payload = $ua->{payloads}[-1]{payload};
	unlike($payload->{prompt}, qr/jane\@example\.com/, 'the image edit prompt is filtered');
}

# image edit strips metadata from the picture as well as filtering the prompt
{
	$PFakeUA2048::FAIL2048 = 1;
	local *subs::ai_model_provider = sub { 'cloudflare' };
	my $png = "\x89PNG\r\n\x1a\n"
		. pack('N', 13) . 'IHDR' . ("\0" x 13) . ("\0" x 4)
		. pack('N', length('secret-location')) . 'tEXt' . 'secret-location' . ("\0" x 4)
		. pack('N', 0) . 'IEND' . ("\0" x 4);
	my $b64 = MIME::Base64::encode_base64($png, '');
	my (undef, undef, $err) = subs::ai_image_edit({
		model => 'cloudflare:test',
		prompt => 'edit the picture',
		image => $b64,
	});
	my $payload = $ua->{payloads}[-1]{payload};
	my $clean = MIME::Base64::decode_base64($payload->{image});
	like($clean, qr/^\x89PNG/s, 'the image bytes survive the edit request');
	unlike($clean, qr/secret-location/, 'image metadata is stripped from the edit request');
}

# ---------------------------------------------------------------- video
{
	$PFakeUA2048::FAIL2048 = 1;
	my (undef, undef, $err) = subs::ai_text_to_video_veo('google:veo-test', 'clip jane@example.com', {});
	ok(defined $err, 'the fake video call reports the stopped provider');
	my $payload = $ua->{payloads}[-1]{payload};
	unlike($payload->{instances}[0]{prompt}, qr/jane\@example\.com/, 'the video prompt is filtered');
}

done_testing();
