#!/usr/bin/env perl
# share_crypto_wrap.pl REQ.json RESP.json
# Wraps a 32-byte share to the browser harness's public keys through the real
# server code (house_key_share_kem_public + house_key_wrap) so
# t/2383-crypto-share-client.t proves the JS client opens what Perl writes.
# JAWN_ROOT names the checkout whose lib/ and t/lib/ are loaded.
use strict;
use warnings;

BEGIN {
	my $root = $ENV{'JAWN_ROOT'} || '';
	unshift @INC, "$root/lib", "$root/t/lib" if length $root;
}

require JSON::PP;
require MIME::Base64;
require JawnOSTest;
require Crypt::PK::X25519;

my ($reqf, $respf) = @ARGV;
my $JSON = JSON::PP->new->utf8->canonical;
my %out = (ok => 0);
eval {
	open my $rf, '<', $reqf or die "read $reqf: $!";
	my $raw = do { local $/; <$rf> };
	close $rf;
	my $req = JSON::PP::decode_json($raw // '{}');
	my $xk = Crypt::PK::X25519->new;
	$xk->import_key_raw(MIME::Base64::decode_base64($req->{'x_pub_raw_b64'} // ''), 'public')
		or die "bad X25519 public key\n";
	my $secret = MIME::Base64::decode_base64($req->{'secret_b64'} // '');
	die "bad secret\n" unless length($secret) == 32;
	my $kem_b64 = $req->{'kem_spki_b64'} // '';
	my $kem_pem = &subs::house_key_share_kem_public($kem_b64);
	die "the ML-KEM-768 SPKI was refused\n" unless defined $kem_pem;
	my $blob3 = &subs::house_key_wrap($secret, { x25519 => $xk, mlkem768 => $kem_pem });
	die "alg 3 wrap failed\n" unless defined $blob3;
	my $blob1 = &subs::house_key_wrap($secret, $xk);
	die "alg 1 wrap failed\n" unless defined $blob1;
	$out{'ok'} = 1;
	$out{'kem_spki_accepted'} = 1;
	$out{'blob3_b64'} = $blob3;
	$out{'blob1_b64'} = $blob1;
	$out{'alg3'} = unpack('C', substr(MIME::Base64::decode_base64($blob3), 5, 1));
	$out{'alg1'} = unpack('C', substr(MIME::Base64::decode_base64($blob1), 5, 1));
};
$out{'error'} = "$@" unless $out{'ok'};
open my $of, '>', $respf or die "write $respf: $!";
print {$of} $JSON->encode(\%out);
close $of;
exit 0;
