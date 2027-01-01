#!/usr/bin/perl
# tests-for: kernel/Cargo.toml kernel/Cargo.lock kernel/crates/j-remote/Cargo.toml kernel/crates/j-remote/src/lib.rs docs/j-kernel.md
# covers:    J parallel slice X1: the host-testable remote endpoint capability and
#            Crew job envelope (attenuated capability token/ops, Crew job kind,
#            job id, deadline, bounded payload; signed-transport seam; refusal of
#            unknown kind, oversize, bad magic/checksum/job id, expired deadline,
#            mismatched job id and a capability wider than granted).

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/kernel/Cargo.toml";
like(read_file($manifest), qr/"crates\/(?:j-remote|\*)"/, 'j-remote is covered by the kernel workspace members');
my $crate_manifest = read_file("$root/kernel/crates/j-remote/Cargo.toml");
like($crate_manifest, qr/^name = "j-remote"$/m, 'j-remote manifest names j-remote');
unlike($crate_manifest, qr/^\[dependencies\]/m, 'j-remote has no dependencies');
my $lib = read_file("$root/kernel/crates/j-remote/src/lib.rs");
like($lib, qr/#!\[cfg_attr\(not\(test\), no_std\)\]/, 'j-remote is no_std outside tests');
like($lib, qr/MAGIC: \[u8; 8\] = \*b"JREMOTE1"/, 'the envelope magic is JREMOTE1');
like($lib, qr/pub const FORMAT_VERSION: u16 = 1;/, 'the format version is 1');
like($lib, qr/pub const FIXED_HEADER_SIZE: usize = 96;/, 'the fixed header is 96 bytes');
like($lib, qr/pub const MAX_JOB_ID: usize = 48;/, 'the job id is bounded to 48 bytes');
like($lib, qr/pub const MAX_PAYLOAD: usize = 1024;/, 'the payload is bounded to 1024 bytes');
like($lib, qr/pub const OP_INVOKE: u32 = 0x1;/, 'the capability operation mask names invoke');
like($lib, qr/pub enum RemoteError/, 'a bounded error enum is exported');
like($lib, qr/pub enum JobKind/, 'the fixed job-kind registry is exported');
like($lib, qr/ProcessHost = 11/, 'the registry carries the ProcessHost bootstrap kind');
like($lib, qr/pub struct CapScope/, 'the attenuated capability scope is exported');
like($lib, qr/pub fn attenuate\(/, 'capability attenuation is exported');
like($lib, qr/pub fn check_capability\(/, 'the capability check is exported');
like($lib, qr/pub struct JobId/, 'the job id type is exported');
like($lib, qr/pub struct Header/, 'the envelope header is exported');
like($lib, qr/pub struct Decoded/, 'the decoded envelope view is exported');
like($lib, qr/pub fn checksum32\(/, 'the FNV-1a header checksum is exported');
like($lib, qr/pub fn check_deadline\(/, 'the deadline check is exported');
like($lib, qr/pub fn encode\(/, 'envelope encoding is exported');
like($lib, qr/pub fn decode\(/, 'envelope decoding is exported');
like($lib, qr/pub trait TransportAuth/, 'the signed-transport seam trait is exported');
like($lib, qr/pub fn accept_frame/, 'the accept_frame seam is exported');
like($lib, qr/fn round_trip_header_payload_and_job_kind/, 'a crate test pins the round trip and job kinds');
like($lib, qr/fn buffer_too_small_bad_magic_version_and_checksum_are_refused/, 'a crate test pins buffer/magic/version/checksum refusal');
like($lib, qr/fn unknown_kind_and_oversize_payload_are_refused/, 'a crate test pins unknown-kind and oversize refusal');
like($lib, qr/fn bad_job_id_flags_and_capability_bits_are_refused/, 'a crate test pins bad job-id/flags/capability bits refusal');
like($lib, qr/fn attenuated_capability_cannot_exceed_grant/, 'a crate test pins capability attenuation');
like($lib, qr/fn expired_deadline_and_job_mismatch_are_refused/, 'a crate test pins deadline expiry and job-id mismatch');
like($lib, qr/fn transport_auth_seam_accepts_and_refuses/, 'a crate test pins the signed-transport seam');

my $doc = read_file("$root/docs/j-kernel.md");
like($doc, qr/Remote endpoint capability and Crew job envelope \(X1\)/, 'the X1 section heading is present');
like($doc, qr/X1.*built 2027-01-01/s, 'X1 is recorded built');
like($doc, qr/JREMOTE1/, 'the design docs name the envelope magic');

sub find_exe {
	my ($name, @extra) = @_;
	my @dirs = split /:/, ($ENV{'PATH'} || '');
	push @dirs, @extra;
	for my $dir (@dirs) {
		next unless length $dir;
		return "$dir/$name" if -x "$dir/$name";
	}
	return '';
}
my $cargo = $ENV{'CARGO'} || find_exe('cargo', "$ENV{'HOME'}/.cargo/bin");

SKIP: {
	skip 'no cargo toolchain on this machine', 6 unless length $cargo;
	my $target_dir = tempdir(CLEANUP => 1);
	local $ENV{'CARGO_TARGET_DIR'} = $target_dir;
	local $ENV{'CARGO_BUILD_JOBS'} = 2;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p j-remote 2>&1`;
	is($? >> 8, 0, 'cargo test -p j-remote passes') or diag($out);
	like($out, qr/test result: ok\. 7 passed; 0 failed/, 'the seven j-remote tests passed');
	like($out, qr/round_trip_header_payload_and_job_kind/, 'the round-trip test ran');
	like($out, qr/attenuated_capability_cannot_exceed_grant/, 'the attenuation test ran');
	like($out, qr/expired_deadline_and_job_mismatch_are_refused/, 'the deadline/job-id test ran');
	like($out, qr/transport_auth_seam_accepts_and_refuses/, 'the transport seam test ran');
}

done_testing();
