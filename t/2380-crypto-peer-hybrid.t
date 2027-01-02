#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Crypt.pm perl/subroutines.pl lib/JawnOS/Domain/Loader.pm
# covers:    hybrid peer signatures (Ed25519 + ML-DSA-65, job 00001212): the
#            registry makes the hybrid the current peer_signature row and pure
#            Ed25519 the fallback, new peer keys are hybrid (Ed25519 primary +
#            ML-DSA-65 half), peer_sign_request signs both halves and sends the
#            kind and the ML-DSA-65 key, peer_verify pins a first hybrid contact
#            with its kind and second key, requires BOTH halves for a hybrid
#            peer (a single Ed25519 signature or a wrong ML-DSA-65 signature is
#            refused), never downgrades a pinned hybrid peer, upgrades a peer
#            pinned Ed25519-only when it offers a hybrid whose Ed25519 half is
#            the pinned key and whose ML-DSA-65 half verifies against the key
#            the same request offers (then pins kind + second key), still
#            accepts a pure Ed25519 peer (recorded kind or an old row with no
#            kind), and accepts a pure ML-DSA-65 peer.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64 decode_base64);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::URL;
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

my $dir = tempdir('jawnos-peer-hybrid-XXXXXX', TMPDIR => 1, CLEANUP => 1);

sub keygen {
	my ($name, $alg) = @_;
	my $key = "$dir/$name.key";
	my $pub = "$dir/$name.pub";
	return () unless system('openssl', 'genpkey', '-algorithm', $alg, '-out', $key) == 0;
	return () unless system('openssl', 'pkey', '-in', $key, '-pubout', '-out', $pub) == 0;
	my $pem = read_file($pub);
	return ($key, $pub, $pem);
}

my ($ed_key, $ed_pub_file, $ed_pub) = keygen('ed', 'ED25519');
plan skip_all => 'openssl cannot mint Ed25519' unless $ed_pub;
my ($ed2_key, $ed2_pub_file, $ed2_pub) = keygen('ed2', 'ED25519');
my ($md_key, $md_pub_file, $md_pub) = keygen('md', 'ML-DSA-65');
plan skip_all => 'openssl has no ML-DSA-65' unless $md_pub;
my ($md2_key, $md2_pub_file, $md2_pub) = keygen('md2', 'ML-DSA-65');

sub sign_msg {
	my ($key, $msg, $name) = @_;
	my $in = "$dir/$name.in";
	my $out = "$dir/$name.sig";
	write_file($in, $msg);
	return '' unless system('openssl', 'pkeyutl', '-sign', '-inkey', $key, '-rawin', '-in', $in, '-out', $out) == 0;
	my $sig = read_file($out);
	return $sig;
}

# --- the registry: hybrid current, Ed25519 fallback ---------------------------
is(&subs::crypto_profile_row('peer_signature', 'ed25519')->{'status'}, 'fallback',
	'pure Ed25519 is the peer_signature fallback row');
is(&subs::crypto_profile_row('peer_signature', 'ed25519+ml-dsa-65')->{'status'}, 'current',
	'the Ed25519 + ML-DSA-65 hybrid is the current peer_signature row');
is(&subs::crypto_profile_row('peer_signature', 'ml-dsa-65')->{'status'}, 'current',
	'pure ML-DSA-65 is readable too');
is(&subs::crypto_profile_row('peer_signature', 'ml-dsa-87')->{'status'}, 'planned',
	'ML-DSA-87 is declared planned');
is(&subs::crypto_profile_row('peer_signature', 'ed25519')->{'sig_len'}, 64, 'Ed25519 names its signature size');
is(&subs::crypto_profile_row('peer_signature', 'ml-dsa-65')->{'sig_len'}, 3309, 'ML-DSA-65 names its signature size');
is(&subs::peer_key_kind($ed_pub), 'ed25519', 'an Ed25519 PEM names the ed25519 kind');
is(&subs::peer_key_kind($md_pub), 'ml-dsa-65', 'an ML-DSA-65 PEM names the ml-dsa-65 kind');
my $md_row = &subs::crypto_profile_row('peer_signature', 'ml-dsa-65');
my ($md_b64) = $md_pub =~ /-----BEGIN PUBLIC KEY-----(.+?)-----END PUBLIC KEY-----/s;
$md_b64 =~ s/\s+//g;
is(length(decode_base64($md_b64)), $md_row->{'spki_len'}, 'the ML-DSA-65 SPKI length matches the registry');

# --- the fake request rail ----------------------------------------------------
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
	sub path { return $_[0]{'mojo'}->path }
	sub query { return $_[0]{'mojo'}->query }
	sub path_query { return $_[0]{'mojo'}->path_query }
	sub host { return $_[0]{'host'} }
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
{ package PeerRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]{'rows'} }
}

my $audience = 'example.test';
my $method = 'POST';
my $body = 'app=shower&uuid=tw';
my $body_sha = subs::sha256_hex($body);
my $path_query = '/manager/tasks?x=1';
my $nonce_seq = 0;

# One fresh signed-message slot: the request's message for its own timestamp
# and nonce, so a test signs exactly what the verifier rebuilds.
sub fresh_slot {
	my $ts = int(time());
	my $nonce = sprintf('nonce%012d', ++$nonce_seq);
	my $msg = &subs::peer_sign_message($method, $path_query, $ts, $nonce, $body_sha, $audience);
	return { ts => $ts, nonce => $nonce, msg => $msg };
}

sub build_ctx {
	my ($slot, %o) = @_;
	my $url = PeerURL->new(host => $audience, mojo => Mojo::URL->new("http://$audience$path_query"));
	my $req = PeerReq->new(method => $method, body => $body, url => $url);
	$req->headers->header('X-Peer-Timestamp' => $slot->{'ts'});
	$req->headers->header('X-Peer-Nonce' => $slot->{'nonce'});
	$req->headers->header('X-Peer-Sig-Version' => $o{'version'} // '2');
	$req->headers->header('X-Peer-Body-Sha256' => $body_sha);
	$req->headers->header('X-Peer-Audience' => $audience);
	$req->headers->header('X-Peer-Signature' => encode_base64($o{'sig'} // '', ''));
	$req->headers->header('X-Peer-Key' => encode_base64($o{'key'}, '')) if defined $o{'key'};
	$req->headers->header('X-Peer-Key-Kind' => $o{'kind'}) if defined $o{'kind'};
	$req->headers->header('X-Peer-Key-MLDSA' => encode_base64($o{'mldsa_key'}, '')) if defined $o{'mldsa_key'};
	return $req;
}

sub run_verify {
	my ($rm, $slot, %o) = @_;
	my $pin;
	no warnings 'redefine', 'once';
	local *subs::db_query = sub { return PeerClaim->new(1) };
	local *subs::db_update = sub { my ($t, $v, $w) = @_; $pin = { table => $t, values => $v, where => $w }; return 1 };
	local *subs::rightNow = sub { return 0 };
	my $c = PeerCtx->new(build_ctx($slot, %o));
	my $ok = &subs::peer_verify($c, $rm);
	return ($ok, $pin);
}

# A peer that is only a hub-published mirror entry: the local roster holds the
# hub row (with the entry in its `mirrors` blob), never a row of its own, so the
# uuid update matches no row and the entry in the hub blob is what carries the
# upgrade (job 00001379).
sub run_verify_mirror {
	my ($hub, $mirror, $slot, %o) = @_;
	my @updates;
	no warnings 'redefine', 'once';
	local *subs::db_query = sub { return PeerClaim->new(1) };
	local *subs::db_select = sub { return PeerRows->new([ $hub ]) };
	local *subs::db_update = sub {
		my ($t, $v, $w) = @_;
		push @updates, { table => $t, values => $v, where => $w };
		my $rows = (ref($w) eq 'HASH' && ($w->{'uuid'} // '') eq ($mirror->{'uuid'} // '')) ? 0 : 1;
		return PeerClaim->new($rows);
	};
	local *subs::rightNow = sub { return 0 };
	my $c = PeerCtx->new(build_ctx($slot, %o));
	my $ok = &subs::peer_verify($c, $mirror);
	return ($ok, \@updates);
}

# --- first contact: a hybrid peer pins both halves ----------------------------
{
	my $slot = fresh_slot();
	my $sig = sign_msg($ed_key, $slot->{'msg'}, 'first_ed') . sign_msg($md_key, $slot->{'msg'}, 'first_md');
	is(length($sig), 64 + 3309, 'the hybrid signature is the two raw signatures in order');
	my ($ok, $pin) = run_verify({ signatorial => 'peer-hybrid', uuid => 'rm-1' }, $slot,
		sig => $sig, key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 1, 'a first hybrid contact verifies');
	is($pin->{'table'}, 'remote_machines', 'and pins on the roster row');
	is($pin->{'values'}{'pubkey'}, $ed_pub, 'the Ed25519 half is pinned as pubkey');
	is($pin->{'values'}{'pubkey_kind'}, 'ed25519+ml-dsa-65', 'the kind is pinned beside it');
	is($pin->{'values'}{'pubkey_ml_dsa'}, $md_pub, 'and the ML-DSA-65 half is pinned');
}

# --- a pinned hybrid peer needs both halves and never downgrades ---------------
my $pinned_hybrid = {
	signatorial => 'peer-hybrid', uuid => 'rm-1',
	pubkey => $ed_pub, pubkey_kind => 'ed25519+ml-dsa-65', pubkey_ml_dsa => $md_pub,
};
{
	my $slot = fresh_slot();
	my ($ok) = run_verify($pinned_hybrid, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'h1') . sign_msg($md_key, $slot->{'msg'}, 'h2'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 1, 'a pinned hybrid peer verifies with both halves');
}
{
	my $slot = fresh_slot();
	my ($ok) = run_verify($pinned_hybrid, $slot, sig => sign_msg($ed_key, $slot->{'msg'}, 'h3'), key => $ed_pub);
	is($ok, 0, 'a hybrid peer presenting only an Ed25519 signature is refused (no downgrade)');
}
{
	my $slot = fresh_slot();
	my ($ok) = run_verify($pinned_hybrid, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'h4') . sign_msg($md2_key, $slot->{'msg'}, 'h5'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md2_pub);
	is($ok, 0, 'a wrong ML-DSA-65 signature refuses the hybrid peer');
}
{
	my $slot = fresh_slot();
	my ($ok) = run_verify($pinned_hybrid, $slot,
		sig => sign_msg($ed2_key, $slot->{'msg'}, 'h6') . sign_msg($md_key, $slot->{'msg'}, 'h7'),
		key => $ed2_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 0, 'a wrong Ed25519 signature refuses the hybrid peer');
}
{
	my $slot = fresh_slot();
	my ($ok) = run_verify($pinned_hybrid, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'h8') . sign_msg($md_key, $slot->{'msg'}, 'h9') . 'x',
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 0, 'a malformed hybrid signature length is refused');
}
{
	# the pinned kind is used even when the request claims a different one
	my $slot = fresh_slot();
	my ($ok) = run_verify($pinned_hybrid, $slot, sig => sign_msg($ed_key, $slot->{'msg'}, 'ha'),
		key => $ed_pub, kind => 'ed25519');
	is($ok, 0, 'a pinned hybrid peer cannot re-declare itself ed25519');
}

# --- a pure Ed25519 peer (the migration window) still verifies -----------------
{
	my $slot = fresh_slot();
	my ($ok) = run_verify({ signatorial => 'peer-old', uuid => 'rm-2', pubkey => $ed_pub }, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'o1'), key => $ed_pub);
	is($ok, 1, 'an old pinned row with no kind is read as ed25519 and verifies');
}
{
	my $slot = fresh_slot();
	my ($ok) = run_verify({ signatorial => 'peer-old', uuid => 'rm-2', pubkey => $ed_pub, pubkey_kind => 'ed25519' }, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'o2'), key => $ed_pub, kind => 'ed25519');
	is($ok, 1, 'a pinned ed25519 peer verifies a single Ed25519 signature');
}
# --- an Ed25519-pinned row upgrades to the hybrid on a verified hybrid offer ---
{
	# the row every machine carried before the hybrid became the current row:
	# pubkey pinned Ed25519, no kind recorded, no ML-DSA-65 half. The peer has
	# since minted its ML-DSA-65 key and signs as the hybrid.
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify({ signatorial => 'rm-2', uuid => 'rm-2', pubkey => $ed_pub, pubkey_kind => 'ed25519' }, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'o3') . sign_msg($md_key, $slot->{'msg'}, 'o4'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 1, 'a pinned ed25519 peer that now signs hybrid verifies (upgrade, not downgrade)');
	is($pin->{'table'}, 'remote_machines', 'the verified hybrid offer pins on the roster row');
	is($pin->{'values'}{'pubkey_kind'}, 'ed25519+ml-dsa-65', 'the row records the hybrid kind');
	is($pin->{'values'}{'pubkey_ml_dsa'}, $md_pub, 'and the ML-DSA-65 half it offered');
	ok(!exists $pin->{'values'}{'pubkey'}, 'keeping the pinned Ed25519 key as pubkey');
}
{
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify({ signatorial => 'rm-2', uuid => 'rm-2', pubkey => $ed_pub, pubkey_kind => 'ed25519' }, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'o5') . sign_msg($md2_key, $slot->{'msg'}, 'o6'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 0, 'a hybrid offer whose ML-DSA-65 half is not the offered key is refused');
	is($pin, undef, 'and nothing is pinned');
}
{
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify({ signatorial => 'rm-2', uuid => 'rm-2', pubkey => $ed_pub, pubkey_kind => 'ed25519' }, $slot,
		sig => sign_msg($ed2_key, $slot->{'msg'}, 'o7') . sign_msg($md_key, $slot->{'msg'}, 'o8'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 0, 'a hybrid offer whose Ed25519 half is not the pinned key is refused');
	is($pin, undef, 'and nothing is pinned');
}
{
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify({ signatorial => 'rm-2', uuid => 'rm-2', pubkey => $ed_pub, pubkey_kind => 'ed25519' }, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'o9'), key => $ed_pub, kind => 'ml-dsa-65');
	is($ok, 0, 'a pinned ed25519 peer cannot claim another kind on a request');
	is($pin, undef, 'and nothing is pinned');
}

# --- a pure ML-DSA-65 peer ------------------------------------------------------
{
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify({ signatorial => 'peer-md', uuid => 'rm-3' }, $slot,
		sig => sign_msg($md_key, $slot->{'msg'}, 'm1'), key => $md_pub, kind => 'ml-dsa-65');
	is($ok, 1, 'a first-contact ML-DSA-65 peer verifies');
	is($pin->{'values'}{'pubkey_kind'}, 'ml-dsa-65', 'and pins its kind');
	is($pin->{'values'}{'pubkey'}, $md_pub, 'and its ML-DSA-65 key');
	my $slot2 = fresh_slot();
	($ok) = run_verify({ signatorial => 'peer-md', uuid => 'rm-3', pubkey => $md_pub, pubkey_kind => 'ml-dsa-65' }, $slot2,
		sig => sign_msg($md_key, $slot2->{'msg'}, 'm2'), key => $md_pub, kind => 'ml-dsa-65');
	is($ok, 1, 'and its pinned signature verifies');
}

{
	# first contact cannot pin a kind its offered key does not prove
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify({ signatorial => 'peer-lying', uuid => 'rm-4' }, $slot,
		sig => sign_msg($md_key, $slot->{'msg'}, 'l1'), key => $ed_pub, kind => 'ml-dsa-65');
	is($ok, 0, 'a first contact claiming ml-dsa-65 with an Ed25519 key is refused');
	is($pin, undef, 'and nothing is pinned');
}

# --- this machine's own hybrid key and signed request ---------------------------
{
	my $home = tempdir('jawnos-peer-home-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	local $subs::home_dir = $home;
	my ($key, $pub) = &subs::peer_key_paths();
	ok(-s $key, 'peer_key_paths mints the Ed25519 primary');
	my ($ekey, $epub) = &subs::peer_mldsa_paths();
	ok($ekey && -s $ekey, 'and the ML-DSA-65 half beside it');
	is(&subs::peer_local_kind(), 'ed25519+ml-dsa-65', 'so this machine signs as the hybrid');
	my $ed_pem = read_file($pub);
	my $md_pem = read_file($epub);
	is(&subs::peer_key_kind($ed_pem), 'ed25519', 'the primary is an Ed25519 key');
	is(&subs::peer_key_kind($md_pem), 'ml-dsa-65', 'the second half is an ML-DSA-65 key');
	my $map = &subs::peer_key_map($ed_pem, $md_pem);
	ok($map->{'ed25519'} && $map->{'ml-dsa-65'}, 'both keys map to their kinds');

	my $url = PeerURL->new(host => $audience, mojo => Mojo::URL->new("http://$audience$path_query"));
	my $req = PeerReq->new(method => $method, body => $body, url => $url);
	is(&subs::peer_sign_request($req), 1, 'peer_sign_request signs the request');
	is($req->headers->header('X-Peer-Key-Kind'), 'ed25519+ml-dsa-65', 'naming the hybrid kind');
	my $sig = decode_base64($req->headers->header('X-Peer-Signature') // '');
	is(length($sig), 64 + 3309, 'with both raw signatures in the header');
	ok(length($req->headers->header('X-Peer-Key-MLDSA') // ''), 'and the ML-DSA-65 key offered for the pin');
	my $rm = {
		signatorial => 'self', uuid => 'rm-self',
		pubkey => $ed_pem, pubkey_kind => 'ed25519+ml-dsa-65', pubkey_ml_dsa => $md_pem,
	};
	{
		no warnings 'redefine', 'once';
		local *subs::db_query = sub { return PeerClaim->new(1) };
		local *subs::db_update = sub { return 1 };
		local *subs::rightNow = sub { return 0 };
		my $c = PeerCtx->new($req);
		is(&subs::peer_verify($c, $rm), 1, 'a request signed by this machine verifies against its own public keys');
	}
}

# --- job 00001379: an upgrade never replaces a pinned ML-DSA-65 half ----------
{
	# a half-written row: Ed25519 pinned, pubkey_kind empty, but pubkey_ml_dsa
	# already pins the md2 half. A hybrid offer carrying a different ML-DSA-65
	# key is not an upgrade: the pinned half is the key that has to verify.
	my $half_written = {
		signatorial => 'aa', uuid => 'rm-2',
		pubkey => $ed_pub, pubkey_ml_dsa => $md2_pub,
	};
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify($half_written, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'g1') . sign_msg($md_key, $slot->{'msg'}, 'g2'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 0, 'an upgrade offering a different ML-DSA-65 half than the pinned one is refused');
	is($pin, undef, 'and the pinned ML-DSA-65 half is not replaced');
}
{
	my $half_written = {
		signatorial => 'aa', uuid => 'rm-2',
		pubkey => $ed_pub, pubkey_ml_dsa => $md2_pub,
	};
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify($half_written, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'g3') . sign_msg($md2_key, $slot->{'msg'}, 'g4'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md2_pub);
	is($ok, 1, 'a request proved by the pinned ML-DSA-65 half verifies as the hybrid kind');
	is($pin->{'values'}{'pubkey_kind'}, 'ed25519+ml-dsa-65', 'and pins the hybrid kind');
	is($pin->{'values'}{'pubkey_ml_dsa'}, $md2_pub, 'keeping the same pinned ML-DSA-65 half');
}
{
	my $same = {
		signatorial => 'aa', uuid => 'rm-2',
		pubkey => $ed_pub, pubkey_kind => 'ed25519', pubkey_ml_dsa => $md_pub,
	};
	my $slot = fresh_slot();
	my ($ok, $pin) = run_verify($same, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'g5') . sign_msg($md_key, $slot->{'msg'}, 'g6'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 1, 'an upgrade offering the same ML-DSA-65 half verifies');
	is($pin->{'values'}{'pubkey_kind'}, 'ed25519+ml-dsa-65', 'and pins the hybrid kind');
	is($pin->{'values'}{'pubkey_ml_dsa'}, $md_pub, 'and the same ML-DSA-65 half');
}

# --- job 00001379: a hub-published mirror entry persists its upgrade -----------
{
	my $mirror = {
		uuid => 'rm-laptop', signatorial => 'bb',
		pubkey => $ed_pub, pubkey_kind => 'ed25519',
	};
	my $hub = {
		uuid => 'rm-hub', signatorial => 'hubserver',
		mirrors => encode_json([ { %$mirror } ]),
	};
	my $slot = fresh_slot();
	my ($ok, $updates) = run_verify_mirror($hub, $mirror, $slot,
		sig => sign_msg($ed_key, $slot->{'msg'}, 'r1') . sign_msg($md_key, $slot->{'msg'}, 'r2'),
		key => $ed_pub, kind => 'ed25519+ml-dsa-65', mldsa_key => $md_pub);
	is($ok, 1, 'a hub-published mirror entry verifies its hybrid upgrade');
	my ($hub_update) = grep { ref($_->{'where'}) eq 'HASH' && ($_->{'where'}{'signatorial'} // '') eq 'hubserver' } @$updates;
	ok($hub_update, 'the upgrade writes the hub row whose mirrors blob holds the entry');
	my $list = $hub_update ? (eval { decode_json($hub_update->{'values'}{'mirrors'}) } || []) : [];
	my ($entry) = grep { ref $_ eq 'HASH' && ($_->{'signatorial'} // '') eq 'bb' } @$list;
	is($entry->{'pubkey_kind'}, 'ed25519+ml-dsa-65', 'and the mirror entry records the hybrid kind');
	is($entry->{'pubkey_ml_dsa'}, $md_pub, 'and its ML-DSA-65 half');
}

done_testing();
