# tests-for: lib/JawnOS/Manager/Part01.pm lib/JawnOS/Manager/Part02.pm lib/JawnOS/Manager/Part04.pm lib/JawnOS/Manager/Part12.pm lib/JawnOS/Domain/Notify.pm lib/JawnOS/Domain/Records2.pm lib/JawnOS/Domain/Records.pm lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/Sent.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Run.pm lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Controller/manager_embedded.pm lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Controller/manager_configure2.pm lib/JawnOS/Controller/manager_configure5.pm lib/JawnOS/Controller/manager_mail2.pm lib/JawnOS/Controller/sesh_check.pm lib/JawnOS/Controller/manager_travel.pm lib/JawnOS/Manager/Part17.pm lib/JawnOS/Domain/Backup.pm lib/JawnOS/Domain/Name.pm scripts/security_audit.pl
# covers:    The fourth audit pass: a request timestamp is a number before it
#           reaches a capture filename, a run command loses every shell
#           metacharacter, the QR encodes the URL it was given, and the shells
#           that remain take their words as a list.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Mojo::Message::Request;
use Mojo::URL;
BEGIN { $ENV{'HOME'} = tempdir(CLEANUP => 1) }
use JawnOSTest;

require(root() . '/lib/JawnOS/Manager/Part01.pm');
require(root() . '/lib/JawnOS/Manager/Part12.pm');
require(root() . '/lib/JawnOS/Domain/Records2.pm');

sub source {
	my ($rel) = @_;
	return read_file(root() . '/' . $rel);
}

# --- the timestamp is a number ----------------------------------------------
{
	package FakeC;
	sub new { my ($class, $p) = @_; return bless { p => $p || {} }, $class }
	sub param { my ($s, $k) = @_; return $s->{p}->{$k} }
	package main;
}

for my $bad ( '$(id)', '`id`', '1234; id', '../x', "1234\n5" ) {
	my $c = FakeC->new({ timestamp => $bad });
	my $got = Manager::timestamp_adjuster($c);
	like($got, qr/\A\d{1,16}\z/, "a timestamp of '$bad' becomes a number");
	unlike($got, qr/\Q$bad\E/, "and keeps none of its text");
}

my $good = FakeC->new({ timestamp => '1791953166531' });
is(Manager::timestamp_adjuster($good), '1791953166531', 'a real epoch-millisecond stamp is unchanged');

# --- the run verb loses every shell metacharacter ---------------------------
for my $cmd (
	'perl scripts/x $(id)', 'perl scripts/x `id`', 'git log; rm -rf /',
	'prove t/ "quoted"', 'git log > /tmp/x', 'perl scripts/x [a]',
) {
	my $out = subs::coding_propose_execute({ action => 'run', command => $cmd }, {});
	like($out, qr/^refused:/, "run command '$cmd' is refused");
}

# --- the QR encodes the URL it was given ------------------------------------
is(Manager::qrencode_png(''), '', 'an empty URL makes no QR');
is(Manager::qrencode_png(undef), '', 'an absent URL makes no QR');
my $have_qrencode = grep { -x "$_/qrencode" } split /:/, ($ENV{'PATH'} // '');
SKIP: {
	skip 'qrencode is not installed', 1 unless $have_qrencode;
	my $png = Manager::qrencode_png('https://127.0.0.1/box_office/x?s=secret');
	is(substr($png, 0, 4), "\x89PNG", 'a URL becomes a PNG');
}

# --- the shells still here take their words as a list ------------------------
my $part01 = source('lib/JawnOS/Manager/Part01.pm');
like($part01, qr/\$timestamp =~ \/\\A\\d\{1,16\}\\z\//, 'the capture timestamp is validated');
like($part01, qr/system\('ffmpeg', '-nostdin', '-i', '\/dev\/video0', \$filename\)/,
	'the webcam capture runs in list form');
like($part01, qr/system\('mkdir', '-p', \$filename\)/, 'the capture folder is made in list form');
like($part01, qr/system\('rec', \$filename\)/, 'the microphone capture runs in list form');
unlike($part01, qr/`ffmpeg [^`]*\$filename/, 'no raw capture path reaches a shell');
unlike($part01, qr/`rec \$filename`/, 'no raw recording path reaches a shell');

my $part02 = source('lib/JawnOS/Manager/Part02.pm');
like($part02, qr/system\('ffmpeg', '-nostdin', '-i', '\/dev\/video0', \$filename\)/,
	'the camera bridge runs ffmpeg in list form');
like($part02, qr/system\('play', \$file\)/, 'the audio player runs in list form');

my $part04 = source('lib/JawnOS/Manager/Part04.pm');
like($part04, qr/'magick ' \. &subs::shell_quote\(\$file \. '\[0\]'\)/, 'the thumbnail convert quotes its path');
unlike($part04, qr/'magick "' \. \$file/, 'no raw path is embedded in a double-quoted command');

my $part12 = source('lib/JawnOS/Manager/Part12.pm');
like($part12, qr/&qrencode_png\(\$url\)/, 'the ticket QR asks the helper');
ok(index($part12, "open(my \$fh, '-|', 'qrencode', '-o', '-', \$url)") >= 0, 'the QR helper passes the URL as one argv word');
like($part12, qr/system\('magick', \$file, '-resize'/, 'the avatar thumbnail runs magick in list form');
unlike($part12, qr/qx\/qrencode/, 'no shell report string survives');

my $notify = source('lib/JawnOS/Domain/Notify.pm');
like($notify, qr/my \@am = \('am', 'broadcast'/, 'the notification broadcast runs in list form');
like($notify, qr/system\(\@argv\) if \@argv/, 'the notification sound passes argv');
unlike($notify, qr/`am broadcast/, 'no notification text reaches a shell');

my $sent = source('lib/JawnOS/Domain/Sent.pm');
like($sent, qr/JawnOS::PDF::Store::paper_bytes/, 'the mailed paper is drawn by the store engine');
unlike($sent, qr/weasyprint/, 'and no HTML renderer is invoked');
like($sent, qr/system\('mkdir', '-p', \$destination\)/, 'the attachment folder is made in list form');
like($sent, qr/system\('shred', '-u', \$loc\)/, 'the attachment scratch is shredded in list form');

my $crypt = source('lib/JawnOS/Domain/Crypt.pm');
like($crypt, qr/&subs::shell_quote\(\$key_file\)/, 'peer verification quotes its key path');
like($crypt, qr/&subs::shell_quote\(\$key\)/, 'peer signing quotes its private key path');

my $people = source('lib/JawnOS/Domain/People.pm');
like($people, qr/&subs::shell_quote\(\$key_file\)/,
	'the device signature check quotes its paths');
unlike($people, qr/`mkdir -p \$thumb`/, 'no mail thumbnail folder is made through a shell');
like($people, qr/eval \{ File::Path::make_path\(\$thumb\) \} unless -e \$thumb/,
	'the mail thumbnail folder is made in Perl');

# The archive root is a misc setting a resident can write, so `df -h $dir`
# let a `$(...)` in that setting run. df takes the path as one argv word.
my $sesh = source('lib/JawnOS/Controller/sesh_check.pm');
unlike($sesh, qr/`df -h \$formatted_folder`/, 'no archive path reaches df through a shell');
like($sesh, qr/open\(my \$dfh, '-\\|', 'df', '-h', \$formatted_folder\)/,
	'the archive disk report runs df in list form');

my $travel = source('lib/JawnOS/Controller/manager_travel.pm');
unlike($travel, qr/`mkdir -p "\$folder"`/, 'no guessed picture folder is made through a shell');
like($travel, qr/eval \{ File::Path::make_path\(\$folder\) \}/, 'the guessed picture folder is made in Perl');

my $run = source('lib/JawnOS/Domain/Run.pm');
like($run, qr/\$branch = 'main' unless \$branch =~ \/\\A\[A-Za-z0-9\]/, 'a branch name is a ref, not a shell word');
like($run, qr/system\('cd ' \. &subs::shell_quote\(\$repo\)/, 'the ancestry probe quotes its paths');

my $embedded = source('lib/JawnOS/Domain/Embedded.pm');
like($embedded, qr/opendir\(my \$dh, \$directory\)/, 'the backup list is read in Perl');
unlike($embedded, qr/`ls -t \$directory`/, 'no raw directory reaches ls');

like(source('lib/JawnOS/Controller/manager_misc3.pm'), qr/&subs::shell_quote\(\$base\)/,
	'the code bundle quotes its base hash');
like(source('lib/JawnOS/Controller/manager_embedded.pm'), qr/'nohup sh -c ' \. &subs::shell_quote\(\$command\)/,
	'the USB upload quotes the command it wraps');

like(source('scripts/security_audit.pl'), qr/perl\.shell\.double_quoted/,
	'the audit names a double-quoted system string');

# --- a peer signature is really produced -----------------------------------
# The signing command was once written as a backtick string completed by
# concatenation (`openssl ... -inkey ` . &quote($key)): Perl ran only the
# backticked part, openssl got no key, no signature file appeared, and every
# machine-to-machine POST went out unsigned - the receiver answered 403 or the
# Gate page (v0.1.2659). What peer_verify reads is the headers and the bytes.
{
	my $req = Mojo::Message::Request->new;
	$req->method('POST');
	$req->url(Mojo::URL->new('https://house.example/manager/folders/cloud/space'));
	subs::peer_sign_request($req);
	my $ts    = $req->headers->header('X-Peer-Timestamp');
	my $nonce = $req->headers->header('X-Peer-Nonce');
	my $sig   = $req->headers->header('X-Peer-Signature');
	my $key   = $req->headers->header('X-Peer-Key');
	my $body_sha = $req->headers->header('X-Peer-Body-Sha256');
	my $audience = $req->headers->header('X-Peer-Audience');
	ok($ts && $nonce && $sig && $key && $body_sha && $audience,
		'peer_sign_request sets the v2 headers')
		or diag('ts=' . ($ts // '') . ' nonce=' . ($nonce // '')
			. ' sig=' . length($sig // '') . ' key=' . length($key // ''));

	my $dir = tempdir(CLEANUP => 1);
	my $msg_file = "$dir/message";
	write_file($msg_file, subs::peer_sign_message($req->method, $req->url->path_query, $ts, $nonce, $body_sha, $audience));
	my $sig_file = "$dir/signature";
	my $sig_raw = MIME::Base64::decode_base64($sig // '');
	my $kind = $req->headers->header('X-Peer-Key-Kind') // 'ed25519';
	my $ed_len = 64;
	write_file($sig_file, substr($sig_raw, 0, $ed_len));
	my $key_file = "$dir/pubkey";
	write_file($key_file, MIME::Base64::decode_base64($key // ''));
	is(system('openssl', 'pkeyutl', '-verify', '-pubin', '-inkey', $key_file,
		'-rawin', '-in', $msg_file, '-sigfile', $sig_file), 0,
		'the Ed25519 half peer_verify reads verifies');
	if ($kind eq 'ed25519+ml-dsa-65') {
		my $md_key = $req->headers->header('X-Peer-Key-MLDSA') // '';
		my $md_file = "$dir/pubkey_mldsa";
		my $md_sig = "$dir/signature_mldsa";
		write_file($md_file, MIME::Base64::decode_base64($md_key));
		write_file($md_sig, substr($sig_raw, $ed_len));
		is(system('openssl', 'pkeyutl', '-verify', '-pubin', '-inkey', $md_file,
			'-rawin', '-in', $msg_file, '-sigfile', $md_sig), 0,
			'the ML-DSA-65 half peer_verify reads verifies');
	}
}

# A backtick command completed by concatenation after its closing backtick is
# not the command the author meant: Perl runs the backticked part and joins the
# rest as a string. Pin every file that carried the shape.
my $BROKEN_SHELL = qr/`[^`\s]+ [^`]*`\s*\./;
for my $rel (qw(
	lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/Records.pm lib/JawnOS/Domain/Backup.pm
	lib/JawnOS/Domain/Name.pm lib/JawnOS/Controller/manager_misc3.pm
	lib/JawnOS/Controller/manager_configure5.pm lib/JawnOS/Controller/manager_configure2.pm
	lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Controller/manager_misc5.pm
	lib/JawnOS/Controller/sesh_check.pm lib/JawnOS/Controller/manager_mail2.pm
	lib/JawnOS/Manager/Part17.pm
)) {
	unlike(source($rel), $BROKEN_SHELL, "$rel keeps each shell command in one string");
}


my $backup = source('lib/JawnOS/Domain/Backup.pm');

# --- the seventh pass: Mojo::Util::quote is not a shell quoter --------------
# It escapes only " and \: `$(id)` and a backtick survive it, and the shell runs
# them. Every shell word in the tree now goes through subs::shell_quote, which
# wraps the whole word in single quotes.
like($backup, qr/\$timestamp =~ \/\\A\\d\{10,16\}\\z\//,
	'a backup timestamp is an epoch before it names an archive');
like($backup, qr/sqlite_master where type='table' and name not like 'sqlite_%'/,
	'the backup table route reads sqlite_master through the handle (no sqlite3 CLI)');
like($part04, qr/system\('mkdir', '-p', \$folder\)/,
	'the thumbnail folder is made in list form');
like($part04, qr/system\('shred', '-n', '1', '-u', \$filename\)/,
	'the thumbnail scratch is shredded in list form, one pass (btrfs reflinks the rest away)');
like($part04, qr/&subs::shell_quote\(\$filename\)/,
	'the video thumbnail shell-quotes its path');

my $part13 = source('lib/JawnOS/Manager/Part13.pm');
like($part13, qr/&subs::shell_quote\(\$filename\)/,
	'an uploaded video thumbnail shell-quotes its path');

like(source('lib/JawnOS/Controller/manager_configure5.pm'),
	qr/open\(my \$qr_pipe, '-\\|', 'qrencode', '-o', '-', \$pos\)/,
	'the environment QR passes its text as one argv word');
like(source('scripts/security_audit.pl'), qr/perl\.shell\.mojo_quote/,
	'the audit names a Mojo quote used as a shell quoter');

done_testing();
