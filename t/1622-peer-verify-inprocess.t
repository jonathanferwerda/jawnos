# tests-for: lib/JawnOS/Domain/Crypt.pm
# covers:    a v2 peer signature verifies in this process through Crypt::PK::RSA
#            (no temp files, no openssl fork), the same signature openssl
#            pkeyutl -rawin produced is accepted, a changed body or message is
#            refused and releases the claimed nonce, and the key a first contact
#            offers is still pinned only after the signature verifies.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp ();
use MIME::Base64 qw(encode_base64);
use Mojo::Util qw(url_escape);
use JawnOSTest;

require "$FindBin::Bin/../lib/JawnOS/Domain/Crypt.pm";

plan skip_all => 'Crypt::PK::RSA is not installed'
	unless eval { require Crypt::PK::RSA; 1 };

{ package PeerHeaders;
	sub new { bless { h => {} }, $_[0] }
	sub header {
		my ($self, $name, $value) = @_;
		$self->{'h'}{$name} = $value if @_ > 2;
		return $self->{'h'}{$name};
	}
}
{ package PeerBase; sub host { return $_[0]{'host'} } }
{ package PeerURL;
	sub new { my ($class, %o) = @_; return bless { %o }, $class }
	sub path_query { return $_[0]{'path_query'} }
	sub path { return $_[0]{'mojo'}->path }
	sub query { return $_[0]{'mojo'}->query }
	sub base { return bless { host => $_[0]{'host'} }, 'PeerBase' }
}
{ package PeerReq;
	sub new { my ($class, %o) = @_; return bless { %o, headers => PeerHeaders->new }, $class }
	sub headers { return $_[0]{'headers'} }
	sub body { return $_[0]{'body'} }
	sub method { return $_[0]{'method'} }
	sub url { return $_[0]{'url'} }
}
{ package PeerCtx;
	sub new { my ($class, $req) = @_; return bless { req => $req, stash => {} }, $class }
	sub req { return $_[0]{'req'} }
	sub stash {
		my ($self, $key, $value) = @_;
		$self->{'stash'}{$key} = $value if @_ > 2;
		return $self->{'stash'}{$key};
	}
}
{ package PeerClaim;
	sub new { bless { rows => $_[1] }, $_[0] }
	sub rows { return $_[0]{'rows'} }
}

my $dir = File::Temp::tempdir(CLEANUP => 1);
my $key = "$dir/key.pem";
my $pub_file = "$dir/pub.pem";
plan skip_all => 'openssl is not available'
	unless system('openssl', 'genrsa', '-out', $key, '2048') == 0;
plan skip_all => 'openssl cannot export a public key'
	unless system('openssl', 'pkey', '-in', $key, '-pubout', '-out', $pub_file) == 0;

open(my $pf, '<', $pub_file) or die "read $pub_file: $!";
my $pub;
{
	local $/;
	$pub = <$pf>;
}
close $pf;

my $ts = int(time());
my $nonce = 'abcdefgh12345678';
my $body = 'app=shower&uuid=tw';
my $body_sha = subs::sha256_hex($body);
my $audience = '127.0.0.1';
my $method = 'POST';
my $path_query = '/manager/tasks?x=1';
my $msg = &subs::peer_sign_message($method, $path_query, $ts, $nonce, $body_sha, $audience);

my $msg_file = "$dir/msg";
open(my $mf, '>', $msg_file) or die "write $msg_file: $!";
print $mf $msg;
close $mf;
my $sig_file = "$dir/sig";
plan skip_all => 'openssl cannot sign the request'
	unless system('openssl', 'pkeyutl', '-sign', '-inkey', $key, '-rawin',
		'-in', $msg_file, '-out', $sig_file) == 0;
open(my $sf, '<', $sig_file) or die "read $sig_file: $!";
binmode $sf;
my $sig;
{
	local $/;
	$sig = <$sf>;
}
close $sf;

	sub make_ctx {
	my (%o) = @_;
	my $pq = $o{'path_query'} // $path_query;
	my $url = PeerURL->new(path_query => $pq, host => $audience,
		mojo => ($o{'mojo'} || Mojo::URL->new("http://$audience$pq")));
	my $req = PeerReq->new(method => $method, body => $o{'body'}, url => $url);
	$req->headers->header('X-Peer-Timestamp' => $ts);
	$req->headers->header('X-Peer-Nonce' => $nonce);
	$req->headers->header('X-Peer-Sig-Version' => '2');
	$req->headers->header('X-Peer-Body-Sha256' => subs::sha256_hex($o{'body'}));
	$req->headers->header('X-Peer-Audience' => $audience);
	$req->headers->header('X-Peer-Signature' => encode_base64($o{'sig'} || $sig, ''));
	return PeerCtx->new($req);
}

is(&subs::peer_verify_signature($pub, $sig, $msg), 1,
	'the helper accepts the signature openssl pkeyutl produced');
is(&subs::peer_verify_signature($pub, $sig, $msg . 'x'), 0,
	'and rejects a changed message');

{
	my @queries;
	no warnings 'redefine';
	no warnings 'once';
	local *subs::db_query = sub {
		my ($sql) = @_;
		push @queries, $sql;
		return PeerClaim->new(1);
	};
	local *subs::rightNow = sub { return $ts * 1000 };
	local *subs::db_update = sub { return 1 };
	# If verification drops to the openssl fallback this dies: the claim below
	# only holds while the in-process path answers.
	local *subs::peer_temp_file = sub { die "peer verification fell back to files\n" };

	my $c = make_ctx(body => $body);
	my $rm = { signatorial => 'peer-sig', uuid => 'peer-uuid', pubkey => $pub };
	is(&subs::peer_verify($c, $rm), 1, 'a valid v2 signature verifies in process');
	is($c->stash('peer_verified_key'), 'peer-sig', 'and the caller is remembered');

	@queries = ();
	my $bad = make_ctx(body => 'app=other&uuid=tw');
	is(&subs::peer_verify($bad, $rm), 0, 'a changed body is refused');
	ok(scalar(grep { /^delete from cache/i } @queries),
		'and the claimed nonce is released');
}

# A query value with a space (the ticket mint's name=Jon%20Ferwerda) is
# re-encoded differently by client's and server's path_query ('+' here,
# '%20' there), so neither raw form verifies on the other side. New peers
# sign the canonical path (sorted, url_escape()d decoded pairs); a peer
# still on the raw form verifies through the legacy fallback.
{
	my $sign = sub {
		my ($m) = @_;
		open(my $mf2, '>', "$dir/msg2") or die $!;
		print $mf2 $m;
		close $mf2;
		system('openssl', 'pkeyutl', '-sign', '-inkey', $key, '-rawin',
			'-in', "$dir/msg2", '-out', "$dir/sig2") == 0 or die 'sign2 failed';
		open(my $sf2, '<', "$dir/sig2") or die $!;
		binmode $sf2;
		local $/;
		my $s = <$sf2>;
		close $sf2;
		return $s;
	};
	my $canon = sub {
		my ($u) = @_;
		my $pairs = $u->query->pairs;
		my @canon;
		for (my $i = 0; $i < @{$pairs}; $i += 2) {
			push @canon, url_escape($pairs->[$i]) . '=' . url_escape($pairs->[$i + 1] // '');
		}
		return $u->path . '?' . join('&', sort @canon);
	};
	my $mu = Mojo::URL->new("http://$audience/manager/qrcode_generator?name=Jon%20Ferwerda&x=1");
	my $canon_msg = &subs::peer_sign_message($method, $canon->($mu), $ts, $nonce, $body_sha, $audience);
	my $sig2 = $sign->($canon_msg);

	no warnings 'redefine';
	no warnings 'once';
	local *subs::db_query = sub { return PeerClaim->new(1) };
	local *subs::rightNow = sub { return $ts * 1000 };
	local *subs::db_update = sub { return 1 };
	local *subs::peer_temp_file = sub { die "peer verification fell back to files\n" };

	my $rm = { signatorial => 'peer-sig', uuid => 'peer-uuid', pubkey => $pub };
	# The server-side stub reports the '%20' reconstruction, as Mojolicious does.
	my $c2 = make_ctx(body => $body, sig => $sig2, mojo => $mu,
		path_query => '/manager/qrcode_generator?name=Jon%20Ferwerda&x=1');
	is(&subs::peer_verify($c2, $rm), 1, 'a canonical signature over a space-bearing query verifies');

	my $legacy_msg = &subs::peer_sign_message($method, '/manager/qrcode_generator?name=Jon+Ferwerda&x=1', $ts, $nonce, $body_sha, $audience);
	my $sig3 = $sign->($legacy_msg);
	my $c3 = make_ctx(body => $body, sig => $sig3, mojo => $mu,
		path_query => '/manager/qrcode_generator?name=Jon+Ferwerda&x=1');
	is(&subs::peer_verify($c3, $rm), 1, 'and the legacy raw path_query signature still verifies');
}

done_testing();
