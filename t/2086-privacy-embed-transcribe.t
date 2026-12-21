# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/PrivacyFilter.pm docs/privacy-filter.md
# covers:    Embedding texts are filtered before a remote embedding call, and
#            cloud speech transcription is refused while raw audio is not
#            allowed by the privacy policy.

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
require "$FindBin::Bin/../lib/JawnOS/Domain/PrivacyFilter.pm";
require "$FindBin::Bin/../lib/JawnOS/Domain/Ai2.pm";
require "$FindBin::Bin/../lib/JawnOS/Domain/Ai.pm";

package FRes2086;
sub new { my ($c, %a) = @_; bless {%a}, $c }
sub is_success { 1 }
sub code { 200 }
sub json { $_[0]{body} }
sub body { '{}' }
sub headers { bless {}, 'FHdr2086' }
package FHdr2086;
sub header { undef }
package FTx2086;
sub new { my ($c, $res, $err) = @_; bless { res => $res, error => $err }, $c }
sub res { $_[0]{res} }
sub error { $_[0]{error} }
package FUA2086;
sub new { bless { payloads => [], posted => [] }, $_[0] }
sub connect_timeout { $_[0] }
sub inactivity_timeout { $_[0] }
sub request_timeout { $_[0] }
sub post {
	my ($self, $url, @rest) = @_;
	if (($rest[1] // '') eq 'form') {
		push @{ $self->{posted} }, { url => $url, form => $rest[2] };
		return FTx2086->new(FRes2086->new(body => { text => 'hello' }), undef);
	}
	push @{ $self->{payloads} }, { url => $url, payload => $rest[-1] };
	return FTx2086->new(FRes2086->new(body => { embeddings => [ [ 1, 2 ] ] }), undef);
}
package main;

no warnings 'redefine';
my $ua;
local *Mojo::UserAgent::new = sub { $ua = FUA2086->new; return $ua; };
local *subs::ai_key_settings = sub { [] };
local *subs::settings_grabber = sub { { groq_key => 'K', cloudflare_account => 'a', cloudflare_token => 't' } };
local *subs::suds_grabber = sub { undef };
local *subs::note_decrypter = sub { $_[-1] };
local *subs::setting_grabber = sub { '' };
local *subs::ai_provider_is_custom = sub { 0 };

# ---------------------------------------------------------------- embeddings
{
	local *subs::ai_embedding_url = sub { 'https://embed.example/api/embed' };
	local *subs::ai_embedding_local_url = sub { 0 };
	local *subs::ai_embedding_key = sub { 'K' };
	local *subs::ai_embedding_fallback_endpoint = sub { undef };
	my $r = subs::ai_embedding_texts(['mail jane@example.com now'], 'nomic-embed-text', { batch => 1 });
	ok($r->{'ok'}, 'the embedding call succeeds');
	my $input = $ua->{payloads}[-1]{payload}{input}[0];
	unlike($input, qr/jane\@example\.com/, 'the embedding input is filtered');
	like($input, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email label');
}

# ---------------------------------------------------------------- transcription
{
	my ($text, $err) = subs::ai_transcribe_cloud_result('groq:whisper-large-v3', 'RIFFdata', 'en');
	ok(!defined $text, 'raw speech is refused while the privacy filter is on');
	like($err // '', qr/raw speech|audio/, 'and the error names the audio policy');
	is(scalar(@{ $ua->{posted} || [] }), 0, 'no audio was posted');
}
{
	local *subs::privacy_filter_policy = sub { { enabled => 0 } };
	my ($text, $err) = subs::ai_transcribe_cloud_result('groq:whisper-large-v3', 'RIFFdata', 'en');
	is($err, undef, 'an opted-out policy reaches the provider');
	is($text, 'hello', 'and returns its transcript');
	is(scalar(@{ $ua->{posted} || [] }), 1, 'the audio was posted once');
}

# peer transcription follows the same raw-audio policy
{
	local $subs::GUIDE_TIMING_CURRENT = undef;
	my @dispatched;
	local *crew::dispatch = sub {
		my ($name, $args) = @_;
		push @dispatched, [ $name, $args ];
		return { ok => 1, result => { text => 'peer text' } };
	};
	local *subs::privacy_filter_policy = sub { { enabled => 1, media => { audio => 0 } } };
	is(subs::whisper_peer_transcribe('RIFFdata', 'en'), '',
		'raw audio is not sent to a peer while media.audio is off');
	is(scalar(@dispatched), 0, 'the peer was not dispatched');
}
{
	local $subs::GUIDE_TIMING_CURRENT = undef;
	my @dispatched;
	local *crew::dispatch = sub {
		my ($name, $args) = @_;
		push @dispatched, [ $name, $args ];
		return { ok => 1, result => { text => 'peer text' } };
	};
	local *subs::privacy_filter_policy = sub { { enabled => 1, media => { audio => 1 } } };
	is(subs::whisper_peer_transcribe('RIFFdata', 'en'), 'peer text',
		'media.audio=1 allows peer transcription');
	is(scalar(@dispatched), 1, 'the peer received one dispatch');
}

done_testing();
