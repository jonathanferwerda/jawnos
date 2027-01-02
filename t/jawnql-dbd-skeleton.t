# tests-for: lib/DBD/JawnQL.pm lib/Minion/Backend/JawnQL.pm
# covers:    jawnql slice 9 (job 709 child 813) skeleton: DBD::JawnQL
#            framing/Hello/Auth/Status/Backup/Restore/IrQuery/SVC_* errors over
#            a fake jawnqld socket speaking the pinned wire format, and
#            Minion::Backend::JawnQL embedded-mode queue lifecycle
#            (enqueue/dequeue/finish/fail/retry/list/stats/reset) plus
#            the refused DB-backed mode. SQL bodies and DB-backed
#            storage wait on the query-core opcodes and Fran's adapter.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use File::Temp qw(tempdir);
use IO::Socket::UNIX ();
use POSIX ();
use Socket qw(SOCK_STREAM);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
unshift @INC, "$root/lib";

require DBI;
require Minion;
require Minion::Job;
require Minion::Backend::JawnQL;

# --- fake jawnqld: speaks the service wire format independently --------
# frame: u32 payload_len | u8 opcode | u8 flags | u16 reserved |
#        u32 request_id | payload (little-endian)
my $dir = tempdir(CLEANUP => 1);
my $sock_path = "$dir/jawnqld.sock";
my $server = IO::Socket::UNIX->new(
    Type => SOCK_STREAM, Local => $sock_path, Listen => 1,
) or die "fake server listen: $!";
my $pid = fork();
die "fork: $!" unless defined $pid;
if ($pid == 0) {
    my $done = 0;
    while (!$done) {
    my $conn = $server->accept or last;
    my $hello_name = '';
    my $token = '0123456789abcdef';
    my $session = 42;
    my $read_exact = sub {
        my ($n) = @_;
        my $buf = '';
        while (length($buf) < $n) {
            my $chunk = '';
            my $got = sysread($conn, $chunk, $n - length $buf);
            POSIX::_exit(1) unless defined $got && $got > 0;
            $buf .= $chunk;
        }
        return $buf;
    };
    my $send = sub {
        my ($opcode, $id, $payload) = @_;
        print $conn pack('V C C v V', length $payload, $opcode, 0, 0, $id) . $payload;
        $conn->flush;
    };
    my $take_path = sub {
        my ($body) = @_;
        my ($len) = unpack('v', substr($body, 0, 2));
        return substr($body, 2, $len);
    };
    while (1) {
        my $head = eval { $read_exact->(12) } or last;
        my ($len, $opcode, $flags, $reserved, $id) = unpack('V C C v V', $head);
        my $payload = $len ? $read_exact->($len) : '';
        if ($opcode == 1) {    # Hello
            my ($nlen) = unpack('v', substr($payload, 0, 2));
            my $name = substr($payload, 2, $nlen);
            my ($ver) = unpack('v', substr($payload, 2 + $nlen, 2));
            $hello_name = $name;
            $send->(6, $id, pack('Q<', $session) . $token)
                if ($name eq 'test-client' || $name eq 'backend-test') && $ver == 1;
        }
        elsif ($opcode == 2) {    # Auth
            my ($sid, $tok) = unpack('Q< a16', $payload);
            $send->(6, $id, "\1") if $sid == $session && $tok eq $token;
        }
        elsif ($opcode == 5) {    # Status: 13 u64 counters
            $send->(6, $id, pack('Q<13', 1, 2, 3, 0, 0, 100, 5, 2, 7, 9, 11, 22, 33));
        }
        elsif ($opcode == 9) {    # Backup
            my $dest = $take_path->(substr($payload, 24));
            if ($dest eq 'bad') {
                $send->(7, $id, "SVC_HANDLER_ERROR\0boom");
            }
            else {
                $send->(6, $id, "backup-ok:$dest");
            }
        }
        elsif ($opcode == 10) {   # Restore
            $send->(6, $id, 'restore-ok');
        }
        elsif ($opcode == 13) {   # Peer: [24-byte auth][raw JQPEER1 envelope]
            my $body = substr($payload, 24);
            if ($body =~ /^JQPEER1/) {
                $send->(6, $id, $body);
            }
            else {
                $send->(7, $id, "SVC_HANDLER_ERROR\0REPL_BAD_SIGNATURE: envelope is not signed");
            }
        }
        elsif ($opcode == 12) {   # IrQuery: [u16 version][u32 len][plan]
            my $body = substr($payload, 24);
            my ($ver, $len) = unpack('v V', substr($body, 0, 6));
            my $plan = substr($body, 6, $len);
            if ($plan =~ /boom/) {
                $send->(7, $id, "SVC_UNSUPPORTED\0IR query execution awaits the query core");
            }
            elsif ($plan =~ /probe/) {
                $send->(6, $id, qq({"seen_version":$ver,"seen_len":$len}));
            }
            else {
                $send->(6, $id, '{"columns":["id"],"rows":[[7]],"rows_affected":0,"last_insert_id":3}');
            }
        }
        elsif ($opcode == 15) {   # Jawncode lookup/read/program bodies
            my ($sid, $tok) = unpack('Q< a16', substr($payload, 0, 24));
            my $body = substr($payload, 24);
            my $ver = ord(substr($body, 0, 1));
            my $op = ord(substr($body, 1, 1));
            my ($qlen) = unpack('v', substr($body, 2, 2));
            my $q = substr($body, 4, $qlen);
            my $at = 4 + $qlen;
            my $u16 = sub { my ($p) = @_; my ($l) = unpack('v', substr($body, $p, 2)); return (substr($body, $p + 2, $l), $p + 2 + $l); };
            my $send_u16 = sub { my ($t) = @_; return pack('v', length $t) . $t; };
            if ($sid != $session || $tok ne $token) {
                $send->(7, $id, "SVC_UNAUTHORIZED\0bad session");
            }
            elsif ($op == 1) {
                my $flags = ord(substr($body, $at, 1));
                my $rAt = $at + 1;
                my $surface = '';
                if ($flags & 1) { my ($s, $p) = $u16->($rAt); $surface = $s; $rAt = $p; }
                my $app = '';
                if ($flags & 2) { my ($s, $p) = $u16->($rAt); $app = $s; $rAt = $p; }
                if ($flags & 4) {
                    my ($dim) = unpack('V', substr($body, $rAt, 4));
                    $rAt += 4 + $dim * 4;
                }
                my ($limit) = unpack('V', substr($body, $rAt, 4));
                if ($q eq 'boom') {
                    $send->(7, $id, "SVC_UNSUPPORTED\0jawncode not wired");
                }
                elsif ($q eq 'none') {
                    $send->(6, $id, "\0");
                }
                elsif ($ver == 1 && $q eq 'count threads' && $surface eq 'voice'
                    && $app eq 'mailbox' && $limit == 7) {
                    my $name = 'mailbox_count_threads';
                    my $canon = '(define-capability (mailbox_count_threads))';
                    my $ir = 'row-ir';
                    $send->(6, $id, pack('C', 1) . $send_u16->($name)
                        . pack('q<', 42) . $send_u16->($canon) . $send_u16->($ir));
                }
                else {
                    $send->(7, $id, "SVC_BAD_FRAME\0unexpected jawncode lookup");
                }
            }
            elsif ($op == 2) {
                my $flags = ord(substr($body, $at, 1));
                my $readAt = $at + 1;
                my $surface = '';
                if ($flags & 1) { my ($s, $p) = $u16->($readAt); $surface = $s; $readAt = $p; }
                my $app = '';
                if ($flags & 2) { my ($s, $p) = $u16->($readAt); $app = $s; $readAt = $p; }
                my ($limit) = unpack('V', substr($body, $readAt, 4));
                if ($ver == 1 && $q eq 'count threads' && $surface eq 'voice'
                    && $app eq 'mailbox' && $limit == 3) {
                    $send->(6, $id, pack('V', 1) . $send_u16->('mailbox_count_threads')
                        . $send_u16->('(define-capability (mailbox_count_threads))'));
                }
                else {
                    $send->(7, $id, "SVC_BAD_FRAME\0unexpected jawncode read");
                }
            }
            elsif ($op == 3) {
                my $flags = ord(substr($body, $at, 1));
                my $readAt = $at + 1;
                my $now;
                if ($flags & 1) { $now = (unpack('q<', substr($body, $readAt, 8)))[0]; $readAt += 8; }
                my $place = '';
                if ($flags & 2) { my ($s, $p) = $u16->($readAt); $place = $s; $readAt = $p; }
                my @allowed;
                if ($flags & 4) {
                    my ($n) = unpack('v', substr($body, $readAt, 2)); $readAt += 2;
                    for (1 .. $n) { my ($s, $p) = $u16->($readAt); push @allowed, $s; $readAt = $p; }
                }
                my @confirmed;
                if ($flags & 8) {
                    my ($n) = unpack('v', substr($body, $readAt, 2)); $readAt += 2;
                    for (1 .. $n) { my ($s, $p) = $u16->($readAt); push @confirmed, $s; $readAt = $p; }
                }
                if ($ver == 1 && $q =~ /\(program p /
                    && defined $now && $now == 1700000000000 && $place eq 'home') {
                    my $call = $send_u16->('a') . $send_u16->('read')
                        . $send_u16->('records') . pack('C', 0) . pack('C', 1) . pack('C', 1)
                        . $send_u16->('x') . pack('V', 1)
                        . $send_u16->('folder') . $send_u16->('"inbox"');
                    $send->(6, $id, pack('V', 1) . $send_u16->('p')
                        . $send_u16->('value-text') . $send_u16->('read')
                        . pack('C', 0) . pack('V', 1) . $call);
                }
                elsif ($ver == 1 && $q =~ /\(program q /
                    && defined $now && $now == 1700000000000 && $place eq 'home'
                    && join(',', @allowed) eq 'market_add_item'
                    && join(',', @confirmed) eq 'market_add_item') {
                    my $call = $send_u16->('market_add_item') . $send_u16->('write')
                        . $send_u16->('records') . pack('C', 0) . pack('C', 1) . pack('C', 0)
                        . pack('V', 0);
                    $send->(6, $id, pack('V', 1) . $send_u16->('q')
                        . $send_u16->('wrote') . $send_u16->('write')
                        . pack('C', 0) . pack('V', 1) . $call);
                }
                else {
                    $send->(7, $id, "SVC_BAD_FRAME\0unexpected jawncode program");
                }
            }
            else {
                $send->(7, $id, "SVC_BAD_FRAME\0unexpected jawncode op");
            }
        }
        elsif ($opcode == 8) {    # Bye
            $send->(6, $id, '');
            $done = 1 if $hello_name eq 'backend-test';
            last;
        }
        else {
            $send->(7, $id, "SVC_UNSUPPORTED\0nope");
        }
    }
    close $conn;
    }
    POSIX::_exit(0);
}
$server->close;

# --- DBD::JawnQL client ---------------------------------------------------
my $dbh = DBI->connect("dbi:JawnQL:socket=$sock_path;name=test-client", '', '', {
    RaiseError => 0, PrintError => 0,
});
ok($dbh, 'DBD::JawnQL connects and completes Hello') or diag($DBI::errstr);
is($dbh->ping, 1, 'ping is an Auth round-trip');
my $status = $dbh->func('jawnql_status');
is($status->{sessions}, 1, 'status decodes the counter sequence');
is($status->{wal_bytes}, 100, 'status counter order matches the service');
is($status->{p95_ms}, 22, 'status percentiles decode');
is($dbh->func('dest.db', 'jawnql_backup'), 'backup-ok:dest.db', 'backup round-trips its report');
is($dbh->func('src.db', 'dst.db', 'jawnql_restore'), 'restore-ok', 'restore round-trips');
my $ok = eval { $dbh->func('bad', 'jawnql_backup'); 1 };
ok(!$ok && $@ =~ /SVC_HANDLER_ERROR: boom/, 'SVC_* error frames surface code and message')
    or diag($@);
my $do_ok = $dbh->do('delete from jobs');
ok(!defined $do_ok && ($dbh->errstr // '') =~ /SVC_UNSUPPORTED/,
    'do() fails SVC_UNSUPPORTED until IR bodies land')
    or diag($dbh->errstr // '');
my $ir = $dbh->func('{"probe":1}', 'jawnql_ir_query');
like($ir, qr/"seen_version":1/, 'IrQuery envelope carries IR body version 1')
    or diag($ir // 'undef');
like($ir, qr/"seen_len":11/, 'IrQuery envelope carries the plan length')
    or diag($ir // 'undef');
my $ir_ok = eval { $dbh->func('boom', 'jawnql_ir_query'); 1 };
ok(!$ir_ok && $@ =~ /SVC_UNSUPPORTED/,
    'the service IR refusal surfaces as SVC_UNSUPPORTED, not faked rows')
    or diag($@);

# Opcode::Peer (13): the raw JQPEER1 envelope goes out and its reply comes back
# byte for byte; a refusal from the daemon's peer handler surfaces as REPL_*.
my $peer_reply = $dbh->func('JQPEER1-signed-bytes', 'jawnql_peer_envelope');
is($peer_reply, 'JQPEER1-signed-bytes', 'jawnql_peer_envelope round-trips the raw envelope bytes')
    or diag($peer_reply // 'undef');
my $peer_bad = eval { $dbh->func('unsigned-bytes', 'jawnql_peer_envelope'); 1 };
ok(!$peer_bad && $@ =~ /REPL_BAD_SIGNATURE/,
    'a peer refusal surfaces the REPL_* code from the service')
    or diag($@);

# Opcode::Jawncode wire bodies (jawncode_wire.rs field order) --------------
my $enc = DBD::JawnQL::_encode_jawncode_lookup({ query => 'count threads',
    surface => 'voice', app => 'mailbox', vector => [0.5, -0.25, 1.0], limit => 7 });
my $want = pack('C C', 1, 1) . pack('v', 13) . 'count threads' . pack('C', 7)
    . pack('v', 5) . 'voice' . pack('v', 7) . 'mailbox'
    . pack('V', 3) . pack('f<*', 0.5, -0.25, 1.0) . pack('V', 7);
is($enc, $want, 'the Jawncode request bytes match the Rust field order');
my $dec = DBD::JawnQL::_decode_jawncode_lookup($enc);
is($dec->{query}, 'count threads', 'the request query decodes');
is($dec->{surface}, 'voice', 'the request surface flag decodes');
is($dec->{app}, 'mailbox', 'the request app flag decodes');
is_deeply($dec->{vector}, [0.5, -0.25, 1.0], 'the request vector decodes little-endian f32');
is($dec->{limit}, 7, 'the request limit decodes');
my $bare = DBD::JawnQL::_encode_jawncode_lookup({ query => 'notes' });
is($bare, pack('C C v', 1, 1, 5) . 'notes' . pack('C V', 0, 1),
    'a bare lookup sets flags=0 and limit=1');
my $cut_bad = 0;
for my $cut (0 .. length($enc) - 1) {
    my $ok = eval { DBD::JawnQL::_decode_jawncode_lookup(substr($enc, 0, $cut)); 1 };
    $cut_bad++ if $ok || $@ !~ /SVC_BAD_FRAME/;
}
is($cut_bad, 0, 'every truncated Jawncode request is refused SVC_BAD_FRAME');
my $pad_ok = eval { DBD::JawnQL::_decode_jawncode_lookup($enc . "\0"); 1 };
ok(!$pad_ok && $@ =~ /SVC_BAD_FRAME/, 'a padded Jawncode request has trailing bytes');
my $bad_ver = $enc;
substr($bad_ver, 0, 1) = chr(9);
my $ver_ok = eval { DBD::JawnQL::_decode_jawncode_lookup($bad_ver); 1 };
ok(!$ver_ok && $@ =~ /SVC_UNSUPPORTED/, 'an unknown Jawncode request version is SVC_UNSUPPORTED');
my $bad_op = $enc;
substr($bad_op, 1, 1) = chr(9);
my $op_ok = eval { DBD::JawnQL::_decode_jawncode_lookup($bad_op); 1 };
ok(!$op_ok && $@ =~ /SVC_BAD_FRAME/, 'an unknown Jawncode op is refused');
my $bad_flags = $bare;
substr($bad_flags, 9, 1) = chr(0b1000_0000);
my $flags_ok = eval { DBD::JawnQL::_decode_jawncode_lookup($bad_flags); 1 };
ok(!$flags_ok && $@ =~ /SVC_BAD_FRAME/, 'unknown Jawncode flags are refused');
my $reply_body = DBD::JawnQL::_encode_jawncode_reply({ name => 'mailbox_count_threads',
    score => -42, canonical => '(define-capability (mailbox_count_threads))', ir => 'row-ir' });
my $rd = DBD::JawnQL::_decode_jawncode_reply($reply_body);
is($rd->{name}, 'mailbox_count_threads', 'the Jawncode reply name decodes');
is($rd->{score}, -42, 'the Jawncode reply signed score decodes');
is($rd->{canonical}, '(define-capability (mailbox_count_threads))',
    'the Jawncode reply canonical plan decodes');
is($rd->{ir}, 'row-ir', 'the Jawncode reply row IR decodes');
is(DBD::JawnQL::_encode_jawncode_reply(undef), "\0", 'a no-hit reply is one zero byte');
is(DBD::JawnQL::_decode_jawncode_reply("\0"), undef, 'found=0 decodes to undef');
my $reply_cut_bad = 0;
for my $cut (0 .. length($reply_body) - 1) {
    my $ok = eval { DBD::JawnQL::_decode_jawncode_reply(substr($reply_body, 0, $cut)); 1 };
    $reply_cut_bad++ if $ok || $@ !~ /SVC_BAD_FRAME/;
}
is($reply_cut_bad, 0, 'every truncated Jawncode reply is refused SVC_BAD_FRAME');
my $reply_pad_ok = eval { DBD::JawnQL::_decode_jawncode_reply($reply_body . "\0"); 1 };
ok(!$reply_pad_ok && $@ =~ /SVC_BAD_FRAME/, 'a padded Jawncode reply has trailing bytes');
my $empty_pad_ok = eval { DBD::JawnQL::_decode_jawncode_reply("\0\0"); 1 };
ok(!$empty_pad_ok && $@ =~ /SVC_BAD_FRAME/, 'a padded no-hit reply has trailing bytes');
my $flag_ok = eval { DBD::JawnQL::_decode_jawncode_reply("\7"); 1 };
ok(!$flag_ok && $@ =~ /SVC_BAD_FRAME/, 'an unknown Jawncode reply flag is refused');
my $jc = $dbh->func({ query => 'count threads', surface => 'voice',
    app => 'mailbox', limit => 7 }, 'jawnql_jawncode_lookup');
ok(ref $jc eq 'HASH', 'the Jawncode lookup round-trips over the socket');
is($jc->{name}, 'mailbox_count_threads', 'the lookup returns the winning capability');
is($jc->{score}, 42, 'the lookup carries the score');
is($jc->{canonical}, '(define-capability (mailbox_count_threads))', 'the lookup carries the plan');
is($jc->{ir}, 'row-ir', 'the lookup carries the row IR');
is($dbh->func({ query => 'none' }, 'jawnql_jawncode_lookup'), undef,
    'found=0 is an undef result, not an error');
my $jc_ok = eval { $dbh->func({ query => 'boom' }, 'jawnql_jawncode_lookup'); 1 };
ok(!$jc_ok && $@ =~ /SVC_UNSUPPORTED/,
    'a Jawncode service refusal surfaces as SVC_UNSUPPORTED') or diag($@);

# Opcode::Jawncode read (2) and program (3) bodies --------------------------
my $read_enc = DBD::JawnQL::_encode_jawncode_read({ query => 'count threads',
    surface => 'voice', app => 'mailbox', limit => 3 });
is($read_enc, pack('C C', 1, 2) . pack('v', 13) . 'count threads' . pack('C', 3)
    . pack('v', 5) . 'voice' . pack('v', 7) . 'mailbox' . pack('V', 3),
    'the Jawncode read request bytes match jawncode_wire.rs');
my $read_dec = DBD::JawnQL::_decode_jawncode_read($read_enc);
is($read_dec->{query}, 'count threads', 'the read request query decodes');
is($read_dec->{surface}, 'voice', 'the read request surface decodes');
is($read_dec->{app}, 'mailbox', 'the read request app decodes');
is($read_dec->{limit}, 3, 'the read request limit decodes');
my $read_cut_bad = 0;
for my $cut (0 .. length($read_enc) - 1) {
    my $ok = eval { DBD::JawnQL::_decode_jawncode_read(substr($read_enc, 0, $cut)); 1 };
    $read_cut_bad++ if $ok || $@ !~ /SVC_BAD_FRAME/;
}
is($read_cut_bad, 0, 'every truncated Jawncode read request is refused SVC_BAD_FRAME');
my $read_pad_ok = eval { DBD::JawnQL::_decode_jawncode_read($read_enc . "\0"); 1 };
ok(!$read_pad_ok && $@ =~ /SVC_BAD_FRAME/, 'a padded Jawncode read request has trailing bytes');
my $read_bad_flags = DBD::JawnQL::_encode_jawncode_read({ query => 'q' });
substr($read_bad_flags, 5, 1) = chr(4);
my $read_flags_ok = eval { DBD::JawnQL::_decode_jawncode_read($read_bad_flags); 1 };
ok(!$read_flags_ok && $@ =~ /SVC_BAD_FRAME/, 'unknown Jawncode read flags are refused');
my $read_rows = [ { name => 'a', ir => 'ir-a' }, { name => 'b', ir => 'ir-b' } ];
my $read_reply = DBD::JawnQL::_encode_jawncode_read_reply($read_rows);
is_deeply(DBD::JawnQL::_decode_jawncode_read_reply($read_reply), $read_rows,
    'the Jawncode read reply rows round-trip');
my $read_reply_cut = 0;
for my $cut (0 .. length($read_reply) - 1) {
    my $ok = eval { DBD::JawnQL::_decode_jawncode_read_reply(substr($read_reply, 0, $cut)); 1 };
    $read_reply_cut++ if $ok || $@ !~ /SVC_BAD_FRAME/;
}
is($read_reply_cut, 0, 'every truncated Jawncode read reply is refused SVC_BAD_FRAME');
my $read_reply_pad = eval { DBD::JawnQL::_decode_jawncode_read_reply($read_reply . "\0"); 1 };
ok(!$read_reply_pad && $@ =~ /SVC_BAD_FRAME/, 'a padded Jawncode read reply has trailing bytes');
my $prog_src = '(program p (call "a"))';
my $prog_enc = DBD::JawnQL::_encode_jawncode_program({ source => $prog_src,
    now_ms => 1700000000000, place => 'home' });
is($prog_enc, pack('C C', 1, 3) . pack('v', length $prog_src) . $prog_src
    . pack('C', 3) . pack('q<', 1700000000000) . pack('v', 4) . 'home',
    'the Jawncode program request bytes match jawncode_wire.rs');
my $prog_dec = DBD::JawnQL::_decode_jawncode_program($prog_enc);
is($prog_dec->{source}, $prog_src, 'the program request source decodes');
is($prog_dec->{now_ms}, 1700000000000, 'the program request now_ms decodes');
is($prog_dec->{place}, 'home', 'the program request place decodes');
my $prog_pol = DBD::JawnQL::_encode_jawncode_program({ source => $prog_src,
    now_ms => 1700000000000, place => 'home', allowed => ['market_add_item'],
    confirmed => [ 'market_add_item', 'page' ] });
is($prog_pol, pack('C C', 1, 3) . pack('v', length $prog_src) . $prog_src
    . pack('C', 15) . pack('q<', 1700000000000) . pack('v', 4) . 'home'
    . pack('v', 1) . pack('v', 15) . 'market_add_item'
    . pack('v', 2) . pack('v', 15) . 'market_add_item' . pack('v', 4) . 'page',
    'the Jawncode program policy lists match jawncode_wire.rs');
my $prog_pol_dec = DBD::JawnQL::_decode_jawncode_program($prog_pol);
is_deeply($prog_pol_dec->{allowed}, ['market_add_item'], 'the program allowed list decodes');
is_deeply($prog_pol_dec->{confirmed}, [ 'market_add_item', 'page' ],
    'the program confirmed list decodes');
my $prog_cut_bad = 0;
for my $cut (0 .. length($prog_enc) - 1) {
    my $ok = eval { DBD::JawnQL::_decode_jawncode_program(substr($prog_enc, 0, $cut)); 1 };
    $prog_cut_bad++ if $ok || $@ !~ /SVC_BAD_FRAME/;
}
is($prog_cut_bad, 0, 'every truncated Jawncode program request is refused SVC_BAD_FRAME');
my $prog_pad_ok = eval { DBD::JawnQL::_decode_jawncode_program($prog_enc . "\0"); 1 };
ok(!$prog_pad_ok && $@ =~ /SVC_BAD_FRAME/, 'a padded Jawncode program request has trailing bytes');
my $prog_bad_flags = DBD::JawnQL::_encode_jawncode_program({ source => 'q' });
substr($prog_bad_flags, 5, 1) = chr(16);
my $prog_flags_ok = eval { DBD::JawnQL::_decode_jawncode_program($prog_bad_flags); 1 };
ok(!$prog_flags_ok && $@ =~ /SVC_BAD_FRAME/, 'unknown Jawncode program flags are refused');
my $prog_results = [ { name => 'p', value => 'value-text', effect => 'read',
    fingerprint => 0, calls => [ { capability => 'a', effect => 'read',
        group => 'records', fingerprint => 0, requires_confirmation => 1, bind => 'x',
        args => [ [ 'folder', '"inbox"' ] ] } ] } ];
my $prog_reply = DBD::JawnQL::_encode_jawncode_program_reply($prog_results);
is_deeply(DBD::JawnQL::_decode_jawncode_program_reply($prog_reply), $prog_results,
    'the Jawncode program reply results round-trip');
my $prog_reply_cut = 0;
for my $cut (0 .. length($prog_reply) - 1) {
    my $ok = eval { DBD::JawnQL::_decode_jawncode_program_reply(substr($prog_reply, 0, $cut)); 1 };
    $prog_reply_cut++ if $ok || $@ !~ /SVC_BAD_FRAME/;
}
is($prog_reply_cut, 0, 'every truncated Jawncode program reply is refused SVC_BAD_FRAME');
my $prog_reply_pad = eval { DBD::JawnQL::_decode_jawncode_program_reply($prog_reply . "\0"); 1 };
ok(!$prog_reply_pad && $@ =~ /SVC_BAD_FRAME/, 'a padded Jawncode program reply has trailing bytes');
my $rd_live = $dbh->func({ query => 'count threads', surface => 'voice',
    app => 'mailbox', limit => 3 }, 'jawnql_jawncode_read');
ok(ref $rd_live eq 'ARRAY' && @$rd_live == 1, 'the Jawncode read op round-trips over the socket');
is($rd_live->[0]{name}, 'mailbox_count_threads', 'the read op returns the winning name');
is($rd_live->[0]{ir}, '(define-capability (mailbox_count_threads))', 'the read op carries the compiled IR');
my $pr_live = $dbh->func({ source => $prog_src, now_ms => 1700000000000,
    place => 'home' }, 'jawnql_jawncode_program');
ok(ref $pr_live eq 'ARRAY' && @$pr_live == 1, 'the Jawncode program op round-trips over the socket');
is($pr_live->[0]{name}, 'p', 'the program op returns the program name');
is($pr_live->[0]{value}, 'value-text', 'the program op returns the value text');
is($pr_live->[0]{calls}[0]{capability}, 'a', 'the program op carries the call record');
is($pr_live->[0]{calls}[0]{bind}, 'x', 'the program op carries the let binding');
is($pr_live->[0]{calls}[0]{requires_confirmation}, 1,
    'the program op carries requires_confirmation');
is_deeply($pr_live->[0]{calls}[0]{args}, [ [ 'folder', '"inbox"' ] ],
    'the program op carries the resolved args');
my $pq_live = $dbh->func({ source => '(program q (call "market_add_item"))',
    now_ms => 1700000000000, place => 'home', allowed => ['market_add_item'],
    confirmed => ['market_add_item'] }, 'jawnql_jawncode_program');
ok(ref $pq_live eq 'ARRAY' && @$pq_live == 1,
    'the Jawncode program op carries the allowed/confirmed lists');
is($pq_live->[0]{name}, 'q', 'the policy program op returns the program name');
is($pq_live->[0]{calls}[0]{requires_confirmation}, 1,
    'the policy program call reports requires_confirmation');
$dbh->disconnect;

# --- DBD::JawnQL::Backend (the JawnOS::DB run_ir seam) --------------------
{
    require DBD::JawnQL;
    my $backend = DBD::JawnQL::Backend->new(socket => $sock_path, name => 'backend-test');
    my $out = $backend->run_ir({ plan => 'inspect' });
    is_deeply($out->{rows}, [[7]], 'Backend run_ir returns the decoded service result');
    is($out->{last_insert_id}, 3, 'Backend run_ir carries last_insert_id through');
    my $backend_ok = eval { $backend->run_ir({ plan => 'boom' }); 1 };
    ok(!$backend_ok && $@ =~ /SVC_UNSUPPORTED/,
        'Backend run_ir surfaces the service refusal honestly')
        or diag($@);
    undef $backend;
}
waitpid($pid, 0);
is($? >> 8, 0, 'fake server saw Hello/Auth/Status/Backup/Restore/IrQuery/Jawncode/Bye and exited');

# --- Minion backend, embedded mode ---------------------------------------
{
    my $minion  = Minion->new(JawnQL => embedded => 1);
    my $backend = $minion->backend;
    my @seen;
    $minion->add_task(echo => sub { my ($job, @args) = @_; push @seen, \@args; return 'done'; });

    my $id = $minion->enqueue('echo', [42], { attempts => 2 });
    ok($id, 'embedded backend enqueues');
    my $info = $backend->dequeue(1, 0.5);
    ok($info, 'embedded backend dequeues');
    is($info->{id}, $id, 'dequeued job is the enqueued one');
    my $job = Minion::Job->new(minion => $minion, %{$info});
    # execute+finish in-process: Minion::Job->perform forks, and an
    # embedded store is per-process by definition.
    $job->execute;
    $job->finish('done');
    is_deeply(\@seen, [[42]], 'the task ran with its args');
    my $stats = $backend->stats;
    is($stats->{finished_jobs}, 1, 'stats count the finished job');
    is($stats->{enqueued_jobs}, 1, 'stats count enqueued jobs');

    my $list = $backend->list_jobs(0, 10, { states => ['finished'] });
    is($list->{total}, 1, 'list_jobs filters by state');
    is($list->{jobs}[0]{result}, 'done', 'list_jobs carries the result');

    # Parent gating: a lax child releases after its parent fails, a
    # strict child does not.
    my $parent = $backend->enqueue('echo', [], {});
    my $strict = $backend->enqueue('echo', [], { parents => [$parent], lax => 0 });
    my $lax    = $backend->enqueue('echo', [], { parents => [$parent], lax => 1 });
    my $pjob   = $backend->dequeue(99, 0, { id => $parent });
    $backend->fail_job($pjob->{id}, $pjob->{retries}, 'nope');
    my $got    = $backend->dequeue(99, 0, {});
    is($got && $got->{id}, $lax, 'lax child dequeues after parent failure, strict waits');
    ok($backend->remove_job($strict), 'remove_job drops the blocked child');

    # Delayed jobs wait their delay out.
    my $delayed = $backend->enqueue('echo', [], { delay => 60 });
    my $early   = $backend->dequeue(99, 0, { id => $delayed });
    ok(!defined $early, 'delayed job is not handed out early');
    $backend->reset({ all => 1 });
    is($backend->stats->{enqueued_jobs}, 0, 'reset(all) clears the store');

    # DB-backed mode opens the local jawnqld Queue=11 socket; a missing daemon
    # is a transport refusal rather than a silent fallback.
    my $refused = eval { Minion::Backend::JawnQL->new(embedded => 0, socket => '/nonexistent/jawnqld.sock'); 1 } ? 0 : 1;
    my $refusal = $@;
    ok($refused, 'DB-backed mode refuses to start without a reachable jawnqld');
    like($refusal, qr/SVC_TRANSPORT: cannot connect to jawnqld/, 'the refusal names the transport seam');
}

subtest 'driver connect emits no SqlEngine registration warnings' => sub {
    my $lib = "$root/lib";
    my $prog = q{eval { DBI->connect(q{dbi:JawnQL:socket=/nonexistent/jawnqld.sock}, q{}, q{}, { RaiseError => 1, PrintError => 0 }) }; print "ran\n";};
    my $out = `'$^X' -I'$lib' -MDBI -MDBD::JawnQL -e '$prog' 2>&1`;
    like($out, qr/^ran$/m, 'the connect attempt still ran');
    unlike($out, qr/Using DBI::DBD::SqlEngine with unregistered driver/, 'no unregistered-driver warning');
    unlike($out, qr/Use of uninitialized value \$drv_prefix/, 'no undef driver-prefix warning');
};

done_testing();
