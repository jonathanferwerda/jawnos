package DBD::JawnQL;

# DBD::JawnQL - a DBI driver skeleton for the jawnqld local service
# (jawnql slice 9, job 709 child 813).
#
# The wire protocol is the service's, pinned in
# engine/crates/jawnql-service/src/lib.rs and transport.rs:
#
#   frame   u32 payload_len | u8 opcode | u8 flags | u16 reserved |
#           u32 request_id | payload        (all little-endian;
#           payload_len counts payload bytes only, header is 12 bytes)
#   Hello=1 payload u16 name_len | name | u16 protocol_version (=1);
#           Result reply u64 session_id | 16-byte token
#   Auth=2  authenticated body, Result payload [1]
#   Query=3 / Commit=4   authenticated bodies (handler codecs land with
#                        the query core; SQL is not wired yet)
#   Status=5             authenticated empty body; Result is 13 u64
#                        counters (StatusMetrics::encode)
#   Result=6 / Error=7   Error payload is "SVC_CODE\0message"
#   Bye=8                authenticated empty body, closes the session
#   Backup=9             authenticated path body (u16 len | path)
#   Restore=10           authenticated u16 src | u16 dest body
#   IrQuery=12           authenticated IR envelope ([u16 version=1]
#                        [u32 plan_len][plan bytes], queue.rs
#                        encode_ir_body); the reply payload is the
#                        service result body (JSON for Backend::run_ir)
#
# Every non-Hello request body is prefixed with the auth block:
# u64 session_id | 16-byte token.
#
# What works today: connect (Hello session), ping (Auth round-trip),
# jawnql_status, jawnql_backup, jawnql_restore, jawnql_ir_query
# (IR envelope round-trip), disconnect (Bye). The service's IR
# executor still refuses with SVC_UNSUPPORTED until the query-core
# IR execution lands server-side; that refusal is surfaced, not faked.
# do/prepare fail with SVC_UNSUPPORTED until the query-core IR bodies
# land on the service (slice 3/6); Minion queue opcodes are proposed
# to the service side (Enqueue/Dequeue/Assistant) but not implemented
# server-side yet. This driver deliberately does not speak FFI: the
# FFI surface is the storage C ABI only (George Michael, #1250).
#
# The driver inherits DBI::DBD::SqlEngine for its handle plumbing
# (the DBD::Mem/File pattern): standalone pure-Perl handle creation
# via DBI::_new_drh/_new_dbh misbehaves on this stack's DBI XS, while
# the SqlEngine path is proven by every DBD::File/CSV/Mem handle.

use strict;
use warnings;

use DBI ();
use DBI::DBD::SqlEngine ();
use Encode ();
use IO::Socket::UNIX ();
use IO::Socket::INET ();

our $VERSION = '0.01';

# Frame opcodes (mirror Opcode in jawnql-service).
use constant {
    OP_HELLO   => 1,
    OP_AUTH    => 2,
    OP_QUERY   => 3,
    OP_COMMIT  => 4,
    OP_STATUS  => 5,
    OP_RESULT  => 6,
    OP_ERROR   => 7,
    OP_BYE     => 8,
    OP_BACKUP  => 9,
    OP_RESTORE => 10,
    OP_IRQUERY => 12,
    OP_PEER    => 13,
    OP_JAWNCODE => 15,
    OP_RETRIEVAL => 16,
};

# queue.rs IR_BODY_VERSION: the IrQuery envelope version.
use constant IR_BODY_VERSION => 1;

# retrieval_wire.rs: the Opcode::Retrieval search body version and flags.
use constant RETRIEVAL_WIRE_VERSION => 1;
use constant RETRIEVAL_SEARCH      => 1;
use constant RETRIEVAL_IMPORT      => 2;
use constant RETRIEVAL_FLAG_INDEX           => 0x0001;
use constant RETRIEVAL_FLAG_UUID            => 0x0002;
use constant RETRIEVAL_FLAG_APP             => 0x0004;
use constant RETRIEVAL_FLAG_KIND            => 0x0008;
use constant RETRIEVAL_FLAG_ACTION_KIND     => 0x0010;
use constant RETRIEVAL_FLAG_FROM            => 0x0020;
use constant RETRIEVAL_FLAG_TO              => 0x0040;
use constant RETRIEVAL_FLAG_INCLUDE_PRIVATE => 0x0080;
use constant RETRIEVAL_FLAG_VECTOR          => 0x0100;

use constant PROTOCOL_VERSION => 1;
use constant TOKEN_LEN        => 16;
use constant MAX_PAYLOAD      => 16 * 1024 * 1024;

# jawncode_wire.rs: the Opcode::Jawncode one-call lookup body.
use constant {
    JAWNCODE_WIRE_VERSION => 1,
    JAWNCODE_LOOKUP       => 1,
    JAWNCODE_READ         => 2,
    JAWNCODE_PROGRAM      => 3,
    FLAG_SURFACE          => 0b0001,
    FLAG_APP              => 0b0010,
    FLAG_VECTOR           => 0b0100,
};

# StatusMetrics counter order (StatusMetrics::encode in the service).
my @STATUS_FIELDS = qw(
    sessions queries commits conflicts auth_failures
    wal_bytes cache_hits cache_misses fsyncs wakeups
    p50_ms p95_ms p99_ms
);

sub status_fields { return @STATUS_FIELDS }

# --- framing (shared constants with the Rust service; the Perl test
# suite pins these bytes independently) --------------------------------

sub _encode_frame {
    my ($opcode, $request_id, $payload) = @_;
    $payload = '' unless defined $payload;
    return pack('V C C v V', length $payload, $opcode, 0, 0, $request_id) . $payload;
}

sub _read_exact {
    my ($sock, $n) = @_;
    my $buf = '';
    while (length($buf) < $n) {
        my $chunk = '';
        my $got = sysread($sock, $chunk, $n - length $buf);
        die "SVC_TRANSPORT: connection closed mid-frame\n" unless defined $got && $got > 0;
        $buf .= $chunk;
    }
    return $buf;
}

sub _read_frame {
    my ($sock) = @_;
    my $head = _read_exact($sock, 12);
    my ($len, $opcode, $flags, $reserved, $request_id) = unpack('V C C v V', $head);
    die "SVC_FRAME_TOO_LARGE: frame payload $len exceeds cap\n" if $len > MAX_PAYLOAD;
    my $payload = $len ? _read_exact($sock, $len) : '';
    return ($opcode, $request_id, $payload);
}

sub _split_error {
    my ($payload) = @_;
    my ($code, $message) = split /\0/, $payload, 2;
    return ($code // '', $message // '');
}

sub _path_body {
    my ($path) = @_;
    die "SVC_BAD_FRAME: empty path\n"                  unless defined $path && length $path;
    die "SVC_BAD_FRAME: path too long for body\n"      if length $path > 0xFFFF;
    return pack('v', length $path) . $path;
}

sub _encode_hello {
    my ($name) = @_;
    $name = 'DBD::JawnQL' unless defined $name && length $name;
    die "SVC_BAD_FRAME: client name too long\n" if length $name > 0xFFFF;
    return pack('v', length $name) . $name . pack('v', PROTOCOL_VERSION);
}

sub _encode_ir_body {
    my ($plan) = @_;
    $plan = '' unless defined $plan;
    return pack('v V', IR_BODY_VERSION, length $plan) . $plan;
}

# --- Opcode::Jawncode bodies (engine/crates/jawnql-service/src/jawncode_wire.rs) --
# Request body:
#   u8 version=1 | u8 op=1 | u16 query_len | query | u8 flags |
#   [u16 surface_len | surface] [u16 app_len | app]
#   [u32 dim | dim f32 LE] | u32 limit
# Reply body:
#   u8 found (0 = none) | u16 name_len | name | i64 score |
#   u16 canonical_len | canonical plan IR | u16 ir_len | row ir

sub _wire_utf8 {
    my ($text) = @_;
    return '' unless defined $text && !ref $text;
    $text = "$text";
    return utf8::is_utf8($text) ? Encode::encode('UTF-8', $text) : $text;
}

sub _wire_u16_str {
    my ($text, $what) = @_;
    my $bytes = _wire_utf8($text);
    die "SVC_BAD_FRAME: jawncode $what is too long\n" if length($bytes) > 0xFFFF;
    return pack('v', length $bytes) . $bytes;
}

sub _wire_get_str {
    my ($body, $at, $what) = @_;
    die "SVC_BAD_FRAME: short jawncode $what length\n" if $$at + 2 > length $body;
    my ($len) = unpack('v', substr($body, $$at, 2));
    $$at += 2;
    die "SVC_BAD_FRAME: short jawncode $what\n" if $$at + $len > length $body;
    my $raw = substr($body, $$at, $len);
    $$at += $len;
    return Encode::decode('UTF-8', $raw);
}

sub _encode_jawncode_lookup {
    my ($request) = @_;
    my %req = ref $request eq 'HASH' ? %$request : (query => $request);
    my $query = defined $req{'query'} && !ref $req{'query'} ? "$req{'query'}" : '';
    my $surface = (defined $req{'surface'} && !ref $req{'surface'} && length "$req{'surface'}")
        ? "$req{'surface'}" : undef;
    my $app = (defined $req{'app'} && !ref $req{'app'} && length "$req{'app'}")
        ? "$req{'app'}" : undef;
    my $vector = ref $req{'vector'} eq 'ARRAY' ? $req{'vector'} : undef;
    my $flags = 0;
    $flags |= FLAG_SURFACE if defined $surface;
    $flags |= FLAG_APP     if defined $app;
    $flags |= FLAG_VECTOR  if defined $vector;
    my $limit = $req{'limit'};
    $limit = 1 unless defined $limit && !ref $limit && $limit =~ /^\d+$/ && $limit >= 1;
    $limit = 0xFFFFFFFF if $limit > 0xFFFFFFFF;
    my $body = pack('C C', JAWNCODE_WIRE_VERSION, JAWNCODE_LOOKUP)
        . _wire_u16_str($query, 'query')
        . pack('C', $flags);
    $body .= _wire_u16_str($surface, 'surface') if defined $surface;
    $body .= _wire_u16_str($app, 'app') if defined $app;
    if (defined $vector) {
        $body .= pack('V', scalar @$vector);
        $body .= pack('f<*', map { 0 + $_ } @$vector) if @$vector;
    }
    $body .= pack('V', $limit);
    return $body;
}

sub _decode_jawncode_lookup {
    my ($body) = @_;
    $body = '' unless defined $body;
    die "SVC_BAD_FRAME: empty jawncode body\n" unless length $body;
    my $version = ord(substr($body, 0, 1));
    die "SVC_UNSUPPORTED: jawncode body version $version is not supported\n"
        if $version != JAWNCODE_WIRE_VERSION;
    die "SVC_BAD_FRAME: short jawncode body\n" if length($body) < 2;
    my $op = ord(substr($body, 1, 1));
    die "SVC_BAD_FRAME: unknown jawncode op $op\n" if $op != JAWNCODE_LOOKUP;
    my $at = 2;
    my $query = _wire_get_str($body, \$at, 'query');
    die "SVC_BAD_FRAME: short jawncode flags\n" if $at >= length $body;
    my $flags = ord(substr($body, $at, 1));
    $at += 1;
    die "SVC_BAD_FRAME: unknown jawncode flags $flags\n"
        if $flags & ~(FLAG_SURFACE | FLAG_APP | FLAG_VECTOR);
    my $surface = ($flags & FLAG_SURFACE) ? _wire_get_str($body, \$at, 'surface') : undef;
    my $app = ($flags & FLAG_APP) ? _wire_get_str($body, \$at, 'app') : undef;
    my $vector;
    if ($flags & FLAG_VECTOR) {
        die "SVC_BAD_FRAME: short jawncode vector dimension\n" if $at + 4 > length $body;
        my ($dim) = unpack('V', substr($body, $at, 4));
        $at += 4;
        die "SVC_BAD_FRAME: short jawncode vector\n" if $dim > int((length($body) - $at) / 4);
        my $raw = substr($body, $at, $dim * 4);
        $at += $dim * 4;
        $vector = [ $dim ? unpack('f<*', $raw) : () ];
    }
    die "SVC_BAD_FRAME: short jawncode limit\n" if $at + 4 > length $body;
    my ($limit) = unpack('V', substr($body, $at, 4));
    $at += 4;
    die "SVC_BAD_FRAME: jawncode body has trailing bytes\n" if $at != length $body;
    return {
        query   => $query,
        surface => $surface,
        app     => $app,
        vector  => $vector,
        limit   => $limit,
    };
}

sub _encode_jawncode_reply {
    my ($hit) = @_;
    return "\0" unless defined $hit && ref $hit eq 'HASH';
    my $name = $hit->{'name'} // '';
    my $score = $hit->{'score'} // 0;
    $score = 0 if ref $score || $score !~ /^-?\d+$/;
    my $canonical = $hit->{'canonical'} // '';
    my $ir = $hit->{'ir'} // '';
    return "\1"
        . _wire_u16_str($name, 'reply name')
        . pack('q<', $score)
        . _wire_u16_str($canonical, 'reply canonical')
        . _wire_u16_str($ir, 'reply ir');
}

sub _decode_jawncode_reply {
    my ($body) = @_;
    $body = '' unless defined $body;
    die "SVC_BAD_FRAME: empty jawncode reply\n" unless length $body;
    my $found = ord(substr($body, 0, 1));
    if ($found == 0) {
        die "SVC_BAD_FRAME: jawncode empty reply has trailing bytes\n" if length($body) != 1;
        return undef;
    }
    die "SVC_BAD_FRAME: unknown jawncode reply flag $found\n" unless $found == 1;
    my $at = 1;
    my $name = _wire_get_str($body, \$at, 'reply name');
    die "SVC_BAD_FRAME: short jawncode reply score\n" if $at + 8 > length $body;
    my ($score) = unpack('q<', substr($body, $at, 8));
    $at += 8;
    my $canonical = _wire_get_str($body, \$at, 'reply canonical');
    my $ir = _wire_get_str($body, \$at, 'reply ir');
    die "SVC_BAD_FRAME: jawncode reply has trailing bytes\n" if $at != length $body;
    return {
        name      => $name,
        score     => $score,
        canonical => $canonical,
        ir        => $ir,
    };
}

# --- Opcode::Jawncode read (2) and program (3) bodies (jawncode_wire.rs) ---
# Read request:  u8 version=1 | u8 op=2 | u16 query | u8 flags |
#                [u16 surface] [u16 app] | u32 limit
# Read reply:    u32 count | { u16 name | u16 ir } *
# Program request: u8 version=1 | u8 op=3 | u16 source | u8 flags |
#                  [i64 now_ms] [u16 place]
# Program reply:  u32 count | { u16 name | u16 value | u16 effect |
#                  u8 fingerprint | u32 calls | { u16 capability | u16 effect |
#                  u16 group | u8 fingerprint | u8 has_bind [u16 bind] |
#                  u32 args | { u16 slot | u16 value } * } * } *

sub _encode_jawncode_read {
    my ($request) = @_;
    my %req = ref $request eq 'HASH' ? %$request : (query => $request);
    my $query = defined $req{'query'} && !ref $req{'query'} ? "$req{'query'}" : '';
    my $surface = (defined $req{'surface'} && !ref $req{'surface'} && length "$req{'surface'}")
        ? "$req{'surface'}" : undef;
    my $app = (defined $req{'app'} && !ref $req{'app'} && length "$req{'app'}")
        ? "$req{'app'}" : undef;
    my $flags = 0;
    $flags |= FLAG_SURFACE if defined $surface;
    $flags |= FLAG_APP     if defined $app;
    my $limit = $req{'limit'};
    $limit = 5 unless defined $limit && !ref $limit && $limit =~ /^\d+$/ && $limit >= 1;
    $limit = 0xFFFFFFFF if $limit > 0xFFFFFFFF;
    my $body = pack('C C', JAWNCODE_WIRE_VERSION, JAWNCODE_READ)
        . _wire_u16_str($query, 'query') . pack('C', $flags);
    $body .= _wire_u16_str($surface, 'surface') if defined $surface;
    $body .= _wire_u16_str($app, 'app') if defined $app;
    return $body . pack('V', $limit);
}

sub _decode_jawncode_read {
    my ($body) = @_;
    $body = '' unless defined $body;
    die "SVC_BAD_FRAME: empty jawncode body\n" unless length $body;
    my $version = ord(substr($body, 0, 1));
    die "SVC_UNSUPPORTED: jawncode body version $version is not supported\n"
        if $version != JAWNCODE_WIRE_VERSION;
    die "SVC_BAD_FRAME: short jawncode body\n" if length($body) < 2;
    my $op = ord(substr($body, 1, 1));
    die "SVC_BAD_FRAME: unknown jawncode op $op\n" if $op != JAWNCODE_READ;
    my $at = 2;
    my $query = _wire_get_str($body, \$at, 'query');
    die "SVC_BAD_FRAME: short jawncode flags\n" if $at >= length $body;
    my $flags = ord(substr($body, $at, 1));
    $at += 1;
    die "SVC_BAD_FRAME: unknown jawncode read flags $flags\n"
        if $flags & ~(FLAG_SURFACE | FLAG_APP);
    my $surface = ($flags & FLAG_SURFACE) ? _wire_get_str($body, \$at, 'surface') : undef;
    my $app = ($flags & FLAG_APP) ? _wire_get_str($body, \$at, 'app') : undef;
    die "SVC_BAD_FRAME: short jawncode limit\n" if $at + 4 > length $body;
    my ($limit) = unpack('V', substr($body, $at, 4));
    $at += 4;
    die "SVC_BAD_FRAME: jawncode body has trailing bytes\n" if $at != length $body;
    return { query => $query, surface => $surface, app => $app, limit => $limit };
}

sub _encode_jawncode_read_reply {
    my ($rows) = @_;
    $rows = [] unless ref $rows eq 'ARRAY';
    my $out = pack('V', scalar @$rows);
    foreach my $row (@$rows) {
        $row = {} unless ref $row eq 'HASH';
        $out .= _wire_u16_str($row->{'name'} // '', 'read name')
            . _wire_u16_str($row->{'ir'} // '', 'read ir');
    }
    return $out;
}

sub _decode_jawncode_read_reply {
    my ($body) = @_;
    $body = '' unless defined $body;
    die "SVC_BAD_FRAME: short jawncode read reply\n" if length($body) < 4;
    my ($count) = unpack('V', substr($body, 0, 4));
    my $at = 4;
    my @rows;
    for (1 .. $count) {
        my $name = _wire_get_str($body, \$at, 'read name');
        my $ir = _wire_get_str($body, \$at, 'read ir');
        push @rows, { name => $name, ir => $ir };
    }
    die "SVC_BAD_FRAME: jawncode read reply has trailing bytes\n"
        if $at != length $body;
    return \@rows;
}

sub _encode_jawncode_program {
    my ($request) = @_;
    my %req = ref $request eq 'HASH' ? %$request : (source => $request);
    my $source = defined $req{'source'} && !ref $req{'source'} ? "$req{'source'}" : '';
    my $now = $req{'now_ms'};
    $now = undef unless defined $now && !ref $now && $now =~ /^-?\d+$/;
    $now = int($now) if defined $now;
    my $place = (defined $req{'place'} && !ref $req{'place'} && length "$req{'place'}")
        ? "$req{'place'}" : undef;
    my $allowed = ref $req{'allowed'} eq 'ARRAY'
        ? [ map { "$_" } grep { defined $_ && !ref $_ && length "$_" } @{ $req{'allowed'} } ] : [];
    my $confirmed = ref $req{'confirmed'} eq 'ARRAY'
        ? [ map { "$_" } grep { defined $_ && !ref $_ && length "$_" } @{ $req{'confirmed'} } ] : [];
    die "SVC_BAD_FRAME: jawncode allowed list is too long\n" if @$allowed > 0xFFFF;
    die "SVC_BAD_FRAME: jawncode confirmed list is too long\n" if @$confirmed > 0xFFFF;
    my $flags = 0;
    $flags |= 0b0010 if defined $place;
    $flags |= 0b0001 if defined $now;
    $flags |= 0b0100 if @$allowed;
    $flags |= 0b1000 if @$confirmed;
    my $body = pack('C C', JAWNCODE_WIRE_VERSION, JAWNCODE_PROGRAM)
        . _wire_u16_str($source, 'program source') . pack('C', $flags);
    $body .= pack('q<', $now) if defined $now;
    $body .= _wire_u16_str($place, 'program place') if defined $place;
    foreach my $pair ([ $allowed, 'program allowed' ], [ $confirmed, 'program confirmed' ]) {
        my ($list, $what) = @$pair;
        next unless @$list;
        $body .= pack('v', scalar @$list) . join('', map { _wire_u16_str($_, $what) } @$list);
    }
    return $body;
}

sub _decode_jawncode_program {
    my ($body) = @_;
    $body = '' unless defined $body;
    die "SVC_BAD_FRAME: empty jawncode body\n" unless length $body;
    my $version = ord(substr($body, 0, 1));
    die "SVC_UNSUPPORTED: jawncode body version $version is not supported\n"
        if $version != JAWNCODE_WIRE_VERSION;
    die "SVC_BAD_FRAME: short jawncode body\n" if length($body) < 2;
    my $op = ord(substr($body, 1, 1));
    die "SVC_BAD_FRAME: unknown jawncode op $op\n" if $op != JAWNCODE_PROGRAM;
    my $at = 2;
    my $source = _wire_get_str($body, \$at, 'program source');
    die "SVC_BAD_FRAME: short jawncode flags\n" if $at >= length $body;
    my $flags = ord(substr($body, $at, 1));
    $at += 1;
    die "SVC_BAD_FRAME: unknown jawncode program flags $flags\n" if $flags & ~0b1111;
    my $now_ms;
    if ($flags & 0b0001) {
        die "SVC_BAD_FRAME: short jawncode program now\n" if $at + 8 > length $body;
        ($now_ms) = unpack('q<', substr($body, $at, 8));
        $at += 8;
    }
    my $place = ($flags & 0b0010) ? _wire_get_str($body, \$at, 'program place') : undef;
    my @allowed;
    if ($flags & 0b0100) {
        my ($n) = _wire_get_string_list($body, \$at, 'program allowed');
        @allowed = @$n;
    }
    my @confirmed;
    if ($flags & 0b1000) {
        my ($n) = _wire_get_string_list($body, \$at, 'program confirmed');
        @confirmed = @$n;
    }
    die "SVC_BAD_FRAME: jawncode body has trailing bytes\n" if $at != length $body;
    return { source => $source, now_ms => $now_ms, place => $place,
             allowed => \@allowed, confirmed => \@confirmed };
}

sub _wire_get_string_list {
    my ($body, $at_ref, $what) = @_;
    die "SVC_BAD_FRAME: short jawncode $what list\n" if $$at_ref + 2 > length $body;
    my ($count) = unpack('v', substr($body, $$at_ref, 2));
    $$at_ref += 2;
    my @items;
    for (1 .. $count) {
        push @items, _wire_get_str($body, $at_ref, $what);
    }
    return \@items;
}

sub _encode_jawncode_program_reply {
    my ($results) = @_;
    $results = [] unless ref $results eq 'ARRAY';
    my $out = pack('V', scalar @$results);
    foreach my $result (@$results) {
        $result = {} unless ref $result eq 'HASH';
        my $calls = ref $result->{'calls'} eq 'ARRAY' ? $result->{'calls'} : [];
        $out .= _wire_u16_str($result->{'name'} // '', 'program name')
            . _wire_u16_str($result->{'value'} // '', 'program value')
            . _wire_u16_str($result->{'effect'} // '', 'program effect')
            . pack('C', $result->{'fingerprint'} ? 1 : 0)
            . pack('V', scalar @$calls);
        foreach my $call (@$calls) {
            $call = {} unless ref $call eq 'HASH';
            my $args = ref $call->{'args'} eq 'ARRAY' ? $call->{'args'} : [];
            $out .= _wire_u16_str($call->{'capability'} // '', 'call capability')
                . _wire_u16_str($call->{'effect'} // '', 'call effect')
                . _wire_u16_str($call->{'group'} // '', 'call group')
                . pack('C', $call->{'fingerprint'} ? 1 : 0)
                . pack('C', $call->{'requires_confirmation'} ? 1 : 0);
            if (defined $call->{'bind'} && !ref $call->{'bind'} && length "$call->{'bind'}") {
                $out .= pack('C', 1) . _wire_u16_str($call->{'bind'}, 'call bind');
            }
            else {
                $out .= pack('C', 0);
            }
            $out .= pack('V', scalar @$args);
            foreach my $pair (@$args) {
                my ($slot, $value) = ref $pair eq 'ARRAY' ? @$pair : ('', '');
                $out .= _wire_u16_str($slot // '', 'call arg slot')
                    . _wire_u16_str($value // '', 'call arg value');
            }
        }
    }
    return $out;
}

sub _decode_jawncode_program_reply {
    my ($body) = @_;
    $body = '' unless defined $body;
    die "SVC_BAD_FRAME: short jawncode program reply\n" if length($body) < 4;
    my ($count) = unpack('V', substr($body, 0, 4));
    my $at = 4;
    my @results;
    for (1 .. $count) {
        my $name = _wire_get_str($body, \$at, 'program name');
        my $value = _wire_get_str($body, \$at, 'program value');
        my $effect = _wire_get_str($body, \$at, 'program effect');
        die "SVC_BAD_FRAME: short jawncode program fingerprint\n" if $at >= length $body;
        my $fingerprint = ord(substr($body, $at, 1)) != 0 ? 1 : 0;
        $at += 1;
        die "SVC_BAD_FRAME: short jawncode program calls\n" if $at + 4 > length $body;
        my ($call_count) = unpack('V', substr($body, $at, 4));
        $at += 4;
        my @calls;
        for (1 .. $call_count) {
            my $capability = _wire_get_str($body, \$at, 'call capability');
            my $ceffect = _wire_get_str($body, \$at, 'call effect');
            my $group = _wire_get_str($body, \$at, 'call group');
            die "SVC_BAD_FRAME: short jawncode call fingerprint\n" if $at >= length $body;
            my $cfp = ord(substr($body, $at, 1)) != 0 ? 1 : 0;
            $at += 1;
            die "SVC_BAD_FRAME: short jawncode call confirmation\n" if $at >= length $body;
            my $creq = ord(substr($body, $at, 1)) != 0 ? 1 : 0;
            $at += 1;
            die "SVC_BAD_FRAME: short jawncode call bind flag\n" if $at >= length $body;
            my $has_bind = ord(substr($body, $at, 1));
            $at += 1;
            my $bind;
            if ($has_bind == 1) {
                $bind = _wire_get_str($body, \$at, 'call bind');
            }
            elsif ($has_bind != 0) {
                die "SVC_BAD_FRAME: bad jawncode call bind flag $has_bind\n";
            }
            die "SVC_BAD_FRAME: short jawncode call args\n" if $at + 4 > length $body;
            my ($arg_count) = unpack('V', substr($body, $at, 4));
            $at += 4;
            my @args;
            for (1 .. $arg_count) {
                my $slot = _wire_get_str($body, \$at, 'call arg slot');
                my $avalue = _wire_get_str($body, \$at, 'call arg value');
                push @args, [ $slot, $avalue ];
            }
            push @calls, {
                capability  => $capability,
                effect      => $ceffect,
                group       => $group,
                fingerprint => $cfp,
                requires_confirmation => $creq,
                bind        => $bind,
                args        => \@args,
            };
        }
        push @results, {
            name        => $name,
            value       => $value,
            effect      => $effect,
            fingerprint => $fingerprint,
            calls       => \@calls,
        };
    }
    die "SVC_BAD_FRAME: jawncode program reply has trailing bytes\n"
        if $at != length $body;
    return \@results;
}

# --- retrieval_wire.rs codecs (Opcode::Retrieval = 16) -------------------

sub _retrieval_str {
    my ($value) = @_;
    $value = '' unless defined $value;
    die "SVC_BAD_FRAME: retrieval string too long\n" if length($value) > 0xFFFF;
    return pack('v', length $value) . $value;
}

sub _retrieval_take {
    my ($payload, $at_ref, $len, $what) = @_;
    die "SVC_BAD_FRAME: short retrieval $what\n"
        if $$at_ref + $len > length($payload);
    my $out = substr($payload, $$at_ref, $len);
    $$at_ref += $len;
    return $out;
}

sub _retrieval_take_str {
    my ($payload, $at_ref, $what) = @_;
    my $len = unpack('v', _retrieval_take($payload, $at_ref, 2, "$what length"));
    return _retrieval_take($payload, $at_ref, $len, $what);
}

sub _encode_retrieval_search {
    my ($request) = @_;
    $request = {} unless ref $request eq 'HASH';
    my $flags = 0;
    $flags |= RETRIEVAL_FLAG_INDEX           if defined $request->{'index'};
    $flags |= RETRIEVAL_FLAG_UUID            if defined $request->{'uuid'};
    $flags |= RETRIEVAL_FLAG_APP             if defined $request->{'app'};
    $flags |= RETRIEVAL_FLAG_KIND            if defined $request->{'kind'};
    $flags |= RETRIEVAL_FLAG_ACTION_KIND     if defined $request->{'action_kind'};
    $flags |= RETRIEVAL_FLAG_FROM            if defined $request->{'from_ms'};
    $flags |= RETRIEVAL_FLAG_TO              if defined $request->{'to_ms'};
    $flags |= RETRIEVAL_FLAG_INCLUDE_PRIVATE if $request->{'include_private'};
    $flags |= RETRIEVAL_FLAG_VECTOR          if ref $request->{'vector'} eq 'ARRAY';
    my $out = pack('C C v', RETRIEVAL_WIRE_VERSION, RETRIEVAL_SEARCH, $flags);
    $out .= _retrieval_str($request->{'text'} // '');
    $out .= _retrieval_str($request->{'index'})       if $flags & RETRIEVAL_FLAG_INDEX;
    $out .= _retrieval_str($request->{'uuid'})        if $flags & RETRIEVAL_FLAG_UUID;
    $out .= _retrieval_str($request->{'app'})         if $flags & RETRIEVAL_FLAG_APP;
    $out .= _retrieval_str($request->{'kind'})        if $flags & RETRIEVAL_FLAG_KIND;
    $out .= _retrieval_str($request->{'action_kind'}) if $flags & RETRIEVAL_FLAG_ACTION_KIND;
    $out .= pack('q<', 0 + $request->{'from_ms'})     if $flags & RETRIEVAL_FLAG_FROM;
    $out .= pack('q<', 0 + $request->{'to_ms'})       if $flags & RETRIEVAL_FLAG_TO;
    if ($flags & RETRIEVAL_FLAG_VECTOR) {
        my @values = @{ $request->{'vector'} };
        $out .= pack('V', scalar @values);
        $out .= pack('f<*', map { 0 + $_ } @values) if @values;
    }
    $out .= pack('V', 0 + ($request->{'limit'} // 10));
    return $out;
}

sub _decode_retrieval_reply {
    my ($payload) = @_;
    die "SVC_BAD_FRAME: short retrieval reply\n"
        unless defined $payload && length($payload) >= 5;
    my $ok = unpack('C', substr($payload, 0, 1));
    die "SVC_BAD_FRAME: retrieval reply is not ok\n" unless $ok == 1;
    my $count = unpack('V', substr($payload, 1, 4));
    my $at = 5;
    my @hits;
    for (1 .. $count) {
        my %hit;
        $hit{'index'}       = _retrieval_take_str($payload, \$at, 'hit index');
        $hit{'pointer'}     = _retrieval_take_str($payload, \$at, 'hit pointer');
        $hit{'uuid'}        = _retrieval_take_str($payload, \$at, 'hit uuid');
        $hit{'app'}         = _retrieval_take_str($payload, \$at, 'hit app');
        $hit{'kind'}        = _retrieval_take_str($payload, \$at, 'hit kind');
        $hit{'action_kind'} = _retrieval_take_str($payload, \$at, 'hit action_kind');
        $hit{'ts'}          = unpack('q<', _retrieval_take($payload, \$at, 8, 'hit ts'));
        $hit{'title'}       = _retrieval_take_str($payload, \$at, 'hit title');
        $hit{'excerpt'}     = _retrieval_take_str($payload, \$at, 'hit excerpt');
        $hit{'score'}       = unpack('d<', _retrieval_take($payload, \$at, 8, 'hit score'));
        my $has_bm25 = unpack('C', _retrieval_take($payload, \$at, 1, 'hit bm25 flag'));
        die "SVC_BAD_FRAME: bad retrieval bm25 flag\n" unless $has_bm25 == 0 || $has_bm25 == 1;
        $hit{'bm25'} = $has_bm25 ? unpack('d<', _retrieval_take($payload, \$at, 8, 'hit bm25')) : undef;
        my $has_vector = unpack('C', _retrieval_take($payload, \$at, 1, 'hit vector flag'));
        die "SVC_BAD_FRAME: bad retrieval vector flag\n" unless $has_vector == 0 || $has_vector == 1;
        $hit{'vector'} = $has_vector ? unpack('d<', _retrieval_take($payload, \$at, 8, 'hit vector')) : undef;
        push @hits, \%hit;
    }
    die "SVC_BAD_FRAME: trailing bytes after retrieval reply\n"
        if $at != length($payload);
    return \@hits;
}

sub _encode_retrieval_import {
    my ($lines) = @_;
    $lines = [$lines] if defined $lines && !ref $lines;
    $lines = [] unless ref $lines eq 'ARRAY';
    die "SVC_BAD_FRAME: too many retrieval import rows\n" if @$lines > 4096;
    my $out = pack('C C V', RETRIEVAL_WIRE_VERSION, RETRIEVAL_IMPORT, scalar @$lines);
    for my $line (@$lines) {
        my $bytes = _wire_utf8($line);
        $out .= pack('V', length $bytes) . $bytes;
    }
    die "SVC_FRAME_TOO_LARGE: retrieval import body exceeds cap\n" if length($out) > MAX_PAYLOAD;
    return $out;
}

sub _decode_retrieval_import_reply {
    my ($payload) = @_;
    die "SVC_BAD_FRAME: short retrieval import reply\n"
        unless defined $payload && length($payload) >= 17;
    my ($ok, $imported, $pages, $last_commit) = unpack('C V V Q<', substr($payload, 0, 17));
    die "SVC_BAD_FRAME: retrieval import reply is not ok\n" unless $ok == 1;
    die "SVC_BAD_FRAME: trailing bytes after retrieval import reply\n"
        if length($payload) != 17;
    return { imported => $imported, pages => $pages, last_commit => $last_commit };
}

sub _authenticated_body {
    my ($session_id, $token, $body) = @_;
    $body = '' unless defined $body;
    $token = substr(($token // '') . ("\0" x TOKEN_LEN), 0, TOKEN_LEN);
    return pack('Q<', $session_id) . $token . $body;
}

sub _decode_status {
    my ($payload) = @_;
    die "SVC_BAD_FRAME: status payload has wrong length\n"
        unless defined $payload && length($payload) == 13 * 8;
    my @values = unpack('Q<13', $payload);
    my %status;
    @status{@STATUS_FIELDS} = @values;
    return \%status;
}

# One request/response round-trip on a priv hash (see DBD::JawnQL::db
# for the registry). Dies with "SVC_CODE: message" on any failure.
sub _request_on {
    my ($priv, $opcode, $payload) = @_;
    my $sock = $priv->{sock};
    die "SVC_TRANSPORT: not connected\n" unless $sock;
    my $request_id = $priv->{next_id}++;
    $priv->{next_id} = 1 if $priv->{next_id} > 0xFFFFFFFE;
    print $sock _encode_frame($opcode, $request_id, $payload);
    $sock->flush;
    my ($reply_opcode, $reply_id, $reply_payload) = _read_frame($sock);
    die "SVC_TRANSPORT: reply id $reply_id does not match request $request_id\n"
        if $reply_id != $request_id;
    if ($reply_opcode == OP_ERROR) {
        my ($code, $message) = _split_error($reply_payload);
        $code = 'SVC_REMOTE_ERROR' unless length $code;
        die length $message ? "$code: $message\n" : "$code\n";
    }
    die "SVC_TRANSPORT: unexpected reply opcode $reply_opcode\n"
        unless $reply_opcode == OP_RESULT;
    return $reply_payload;
}

sub _authenticated_request_on {
    my ($priv, $opcode, $body) = @_;
    my $payload = _authenticated_body($priv->{session_id} // 0, $priv->{token} // '', $body);
    return _request_on($priv, $opcode, $payload);
}

sub _hello_on {
    my ($priv, $name) = @_;
    my $payload = _request_on($priv, OP_HELLO, _encode_hello($name));
    die "SVC_TRANSPORT: hello reply has the wrong length\n"
        unless length($payload) == 8 + TOKEN_LEN;
    my ($session_id, $token) = unpack('Q< a16', $payload);
    return ($session_id, $token);
}

# --- driver (SqlEngine plumbing, DBD::Mem pattern) ----------------------

our @ISA = qw(DBI::DBD::SqlEngine);

my $driver;

sub driver {
    my ($class, $attr) = @_;
    return $driver if $driver;
    $class = 'DBD::JawnQL' unless defined $class && length $class;
    $attr ||= {};
    $attr->{Attribution} = 'DBD::JawnQL skeleton (jawnql slice 9): jawnqld socket protocol';
    # DBI's prefix registry (DBI.pm) hardcodes the known DBDs and does not
    # list DBD::JawnQL, so DBI::DBD::SqlEngine::driver warns that the driver
    # is unregistered while still wiring the SqlEngine handle methods the
    # handle relies on. Swallow only that one notice.
    local $SIG{__WARN__} = sub {
        my ($msg) = @_;
        return if $msg =~ /Using DBI::DBD::SqlEngine with unregistered driver DBD::JawnQL/;
        warn $msg;
    };
    $driver = $class->SUPER::driver($attr);
    return $driver;
}

sub CLONE { undef $driver }

# --- driver handle -------------------------------------------------------

package DBD::JawnQL::dr;

our @ISA           = qw(DBI::DBD::SqlEngine::dr);
our $imp_data_size = 0;

sub connect {
    my ($drh, $dbname, $user, $pass, $attr) = @_;
    $attr ||= {};

    my %dsn = _parse_dsn($dbname);
    my $name = $attr->{jawnql_client_name} || $dsn{name} || 'DBD::JawnQL';

    my $dbh = DBI::_new_dbh($drh, { Name => $dbname });
    return undef unless $dbh;
    my $priv = {
        name       => $name,
        next_id    => 1,
        svc_code   => '',
        svc_error  => '',
    };
    $dbh->{qj_priv} = $priv;

    my $ok = eval {
        my $sock = _open_socket(\%dsn);
        $priv->{sock} = $sock;
        my ($session_id, $token) = DBD::JawnQL::_hello_on($priv, $name);
        $priv->{session_id} = $session_id;
        $priv->{token}      = $token;
        $dbh->STORE('Active', 1);
        1;
    };
    if (!$ok) {
        my $err = _clean_err($@);
        $drh->set_err(1, $err, '08001');
        return undef;
    }
    return $dbh;
}

sub _parse_dsn {
    my ($dbname) = @_;
    $dbname = '' unless defined $dbname;
    my %dsn;
    foreach my $pair (split /;/, $dbname) {
        next unless length $pair;
        my ($k, $v) = split /=/, $pair, 2;
        $dsn{$k} = $v if defined $k && length $k;
    }
    return %dsn;
}

sub _open_socket {
    my ($dsn) = @_;
    if (defined $dsn->{socket} && length $dsn->{socket}) {
        my $sock = IO::Socket::UNIX->new(Peer => $dsn->{socket}, Timeout => 10);
        die "SVC_TRANSPORT: cannot connect to $dsn->{socket}: $!\n" unless $sock;
        return $sock;
    }
    if (defined $dsn->{host} && length $dsn->{host}) {
        my $port = $dsn->{port} || 29470;
        my $sock = IO::Socket::INET->new(PeerHost => $dsn->{host}, PeerPort => $port, Timeout => 10);
        die "SVC_TRANSPORT: cannot connect to $dsn->{host}:$port: $!\n" unless $sock;
        return $sock;
    }
    die "SVC_BAD_FRAME: DSN needs socket=PATH (or host=HOST;port=N)\n";
}

sub _clean_err {
    my ($err) = @_;
    $err = defined $err ? "$err" : '';
    $err =~ s/\s+/ /g;
    $err =~ s/^ | $//g;
    return length $err ? $err : 'connection failed';
}

# --- db handle ----------------------------------------------------------

package DBD::JawnQL::db;

our @ISA           = qw(DBI::DBD::SqlEngine::db);
our $imp_data_size = 0;

# Per-handle private state lives in the tied handle hash
# ($dbh->{qj_priv}), the SqlEngine way: it survives DBI reblessing
# the outer handle to DBI::db after connect returns, unlike a
# refaddr registry keyed on the pre-rebless handle.
sub _priv_of { return $_[0]->{qj_priv} }

# SqlEngine's own validate_STORE_attr looks up DBI->driver_prefix for the
# driver class, which is undef for a driver outside DBI's hardcoded prefix
# table, so every store of our private qj_priv attribute would warn. Keep the
# case-attribute check and return the pair the caller expects.
sub validate_STORE_attr {
    my ($self, $attrib, $value) = @_;
    if ($attrib eq 'sql_identifier_case' || $attrib eq 'sql_quoted_identifier_case') {
        require Carp;
        Carp::croak("attribute '$attrib' must have a value from 1 .. 4 (SQL_IC_UPPER .. SQL_IC_MIXED)")
            if defined $value && ($value < 1 || $value > 4);
    }
    return ($attrib, $value);
}

sub _forget_of {
    my ($self) = @_;
    my $priv = eval { $self->{qj_priv} };
    eval { $self->{qj_priv} = undef };
    return $priv;
}

sub _fail_on {
    my ($self, $code, $message) = @_;
    $code = 'SVC_TRANSPORT' unless defined $code && length $code;
    $message = '' unless defined $message;
    my $text = length $message ? "$code: $message" : $code;
    my $priv = _priv_of($self);
    if ($priv) {
        $priv->{svc_code}  = $code;
        $priv->{svc_error} = $text;
    }
    $self->set_err(1, $text, $code eq 'SVC_UNAUTHORIZED' ? '28000' : '08000');
    return undef;
}

sub _svc_text_on {
    my ($self, $err) = @_;
    my $text = DBD::JawnQL::dr::_clean_err($err);
    my ($code, $message) = $text =~ /^([A-Z_]+)(?::\s*(.*))?$/ ? ($1, $2 // '') : ('SVC_TRANSPORT', $text);
    _fail_on($self, $code, $message);
    return _priv_of($self)->{svc_error};
}

# DBI contract: ping is an Auth round-trip (the session still answers).
sub ping {
    my ($self) = @_;
    my $priv = _priv_of($self);
    return 0 unless $priv && $priv->{sock};
    my $ok = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_AUTH(), '');
        1;
    };
    _svc_text_on($self, $@) if !$ok;
    return $ok ? 1 : 0;
}

sub disconnect {
    my ($self) = @_;
    my $priv = _priv_of($self);
    if ($priv && $priv->{sock} && $priv->{session_id}) {
        eval { DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_BYE(), '') };
    }
    if ($priv && $priv->{sock}) {
        eval { $priv->{sock}->close };
        $priv->{sock} = undef;
    }
    $self->STORE('Active', 0);
    return 1;
}

# DESTROY must stay minimal: it also runs for a handle whose connect
# failed part-way (DBI destroys it on the way out), where STORE calls
# on the dying imp data crash. Just close the socket; the session
# dies with the connection.
sub DESTROY {
    my ($self) = @_;
    my $priv = eval { _forget_of($self) };
    return unless $priv && $priv->{sock};
    eval { $priv->{sock}->close };
    $priv->{sock} = undef;
    return;
}

# Private service methods (not DBI SQL): status counters, online
# backup/restore. These die with the SVC_* code on any failure.
# Call them through DBI's func() dispatch ($dbh->func('jawnql_status')):
# the outer handle reblesses to DBI::db, whose AUTOLOAD does not route
# unknown method names to the implementor class, while func() does.
sub jawnql_status {
    my ($self) = @_;
    my $priv = _priv_of($self);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_STATUS(), '');
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return DBD::JawnQL::_decode_status($payload);
}

sub jawnql_backup {
    my ($self, $dest) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_path_body($dest);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_BACKUP(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return $payload;
}

sub jawnql_restore {
    my ($self, $src, $dest) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_path_body($src) . DBD::JawnQL::_path_body($dest);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_RESTORE(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return $payload;
}

# Opaque signed peer envelope (Opcode::Peer = 13): the raw JQPEER1 request
# bytes travel to the daemon's peer handler and its signed reply envelope comes
# back byte for byte. The SyncKey stays inside jawnqld; the house sends an
# envelope to a peer's /manager/jawnql/peer_envelope route and the far daemon
# answers through this frame. A daemon started without --node/--sync-key-file
# refuses the frame with SVC_UNSUPPORTED, and unsigned or malformed bytes come
# back as SVC_HANDLER_ERROR: REPL_BAD_SIGNATURE / REPL_BAD_BATCH.
sub jawnql_peer_envelope {
    my ($self, $envelope) = @_;
    my $priv = _priv_of($self);
    my $raw = defined $envelope ? "$envelope" : '';
    die "jawnql_peer_envelope needs an envelope\n" unless length $raw;
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_PEER(), $raw);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return $payload;
}

sub jawnql_ir_query {
    my ($self, $plan) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_encode_ir_body($plan);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_IRQUERY(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return $payload;
}

# One-call jawncode capability lookup (Opcode::Jawncode): request is a
# hashref { query, surface, app, vector, limit } (or a bare query string).
# Returns the decoded reply hashref (name, score, canonical, ir) or undef
# when no capability scored.
sub jawnql_jawncode_lookup {
    my ($self, $request) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_encode_jawncode_lookup($request);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_JAWNCODE(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return DBD::JawnQL::_decode_jawncode_reply($payload);
}

# Read-plan execution (op 2): request hashref { query, surface, app, limit };
# returns the decoded arrayref of { name, ir } rows.
sub jawnql_jawncode_read {
    my ($self, $request) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_encode_jawncode_read($request);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_JAWNCODE(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return DBD::JawnQL::_decode_jawncode_read_reply($payload);
}

# Program run (op 3): request hashref { source, now_ms, place }; returns the
# decoded arrayref of { name, value, effect, fingerprint, calls }.
sub jawnql_jawncode_program {
    my ($self, $request) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_encode_jawncode_program($request);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_JAWNCODE(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return DBD::JawnQL::_decode_jawncode_program_reply($payload);
}

sub jawnql_retrieval_search {
    my ($self, $request) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_encode_retrieval_search($request);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_RETRIEVAL(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return DBD::JawnQL::_decode_retrieval_reply($payload);
}

# Batch retrieval_index import (op 2 of Opcode::Retrieval): packs the JSONL
# rows per durable page instead of one Commit page per row. Returns
# { imported, pages, last_commit }.
sub jawnql_retrieval_import {
    my ($self, $lines) = @_;
    my $priv = _priv_of($self);
    my $body = DBD::JawnQL::_encode_retrieval_import($lines);
    my $payload = eval {
        DBD::JawnQL::_authenticated_request_on($priv, DBD::JawnQL::OP_RETRIEVAL(), $body);
    };
    die _svc_text_on($self, $@) . "\n" if $@;
    return DBD::JawnQL::_decode_retrieval_import_reply($payload);
}

# SQL statement bodies are not wired on the service yet (query-core IR
# opcodes land with slices 3/6); fail honestly instead of faking rows.
sub prepare {
    my ($self, $statement, $attr) = @_;
    _fail_on($self, 'SVC_UNSUPPORTED',
        'SQL statement bodies wait for the query-core IR opcodes (slice 9 skeleton)');
    return undef;
}

sub do {
    my ($self, $statement, $attr, @bind) = @_;
    _fail_on($self, 'SVC_UNSUPPORTED',
        'SQL statement bodies wait for the query-core IR opcodes (slice 9 skeleton)');
    return undef;
}

# --- statement handle: exists so $dbh->prepare has a type to refuse ---

package DBD::JawnQL::st;

our @ISA           = qw(DBI::DBD::SqlEngine::st);
our $imp_data_size = 0;

sub execute {
    my ($self) = @_;
    return $self->set_err(1, 'SVC_UNSUPPORTED: statement execution is not wired', '0A000');
}

# --- JawnOS::DB backend over this driver (slice 9 cutover seam) --------
#
# A run_ir backend for JawnOS::DB: the logical IR plan hashref is
# canonical-JSON encoded as the IrQuery plan bytes, and the service
# result body is JSON-decoded back to the {columns, rows,
# rows_affected, last_insert_id} hashref JawnOS::DB expects. The
# service executor is not landed yet, so a live daemon answers
# SVC_UNSUPPORTED and run_ir dies with that instead of faking rows;
# house_connection falls back to SQLite when this backend cannot
# even connect.
package DBD::JawnQL::Backend;

use Carp qw(croak);

sub new {
    my ($class, %opt) = @_;
    my $dsn;
    if (defined $opt{'socket'} && length $opt{'socket'}) {
        $dsn = 'socket=' . $opt{'socket'};
    }
    elsif (defined $opt{'host'} && length $opt{'host'}) {
        $dsn = 'host=' . $opt{'host'} . ';port=' . ($opt{'port'} || 29470);
    }
    else {
        croak 'DBD::JawnQL::Backend: socket (or host/port) is required';
    }
    $dsn .= ';name=' . $opt{'name'} if defined $opt{'name'} && length $opt{'name'};
    my $dbh = DBI->connect('dbi:JawnQL:' . $dsn, '', '', { RaiseError => 1, PrintError => 0 });
    croak 'DBD::JawnQL::Backend: cannot connect to jawnqld' unless $dbh;
    return bless { dbh => $dbh }, $class;
}

sub dbh { return $_[0]{dbh} }

sub run_ir {
    my ($self, $plan) = @_;
    croak 'DBD::JawnQL::Backend: run_ir needs a plan hashref' unless ref $plan eq 'HASH';
    require JSON::PP;
    my $json = JSON::PP->new->canonical(1);
    my %wire = %$plan;
    $wire{'_tx'} = $self->{tx} if defined $self->{tx};
    my $payload = $self->{dbh}->func($json->encode(\%wire), 'jawnql_ir_query');
    my $out = eval { $json->decode($payload) };
    croak 'DBD::JawnQL::Backend: the jawnqld IR reply is not a JSON object'
        unless ref $out eq 'HASH';
    return $out;
}

# --- transactions (job 00001354) -------------------------------------------
# JawnOS::DB->tx over the real daemon: tx_begin opens a staged transaction on
# the handler and returns a random token (SVC-exactly: the daemon mints it),
# every plan sent while the transaction is open carries it in `_tx` so a
# transaction is bound to the backend that opened it, tx_commit applies every
# staged change in one durable transaction and tx_rollback drops the buffer.
# An uncommitted transaction is rolled back on disconnect.

sub tx {
    my ($self, $callback) = @_;
    croak 'DBD::JawnQL::Backend: tx needs a coderef' unless ref $callback eq 'CODE';
    $self->begin_work;
    my $out = eval { my $result = $callback->(); $self->commit; $result };
    if (my $error = $@) {
        eval { $self->rollback };
        die $error;
    }
    return $out;
}

sub begin_work {
    my ($self) = @_;
    croak 'DBD::JawnQL::Backend: a transaction is already open' if defined $self->{tx};
    my $reply = $self->run_ir({ plan => 'tx_begin' });
    my $token = $reply->{'tx'};
    croak 'DBD::JawnQL::Backend: the daemon did not return a transaction token'
        unless defined $token && !ref $token && length $token;
    $self->{tx} = "$token";
    return 1;
}

sub commit {
    my ($self) = @_;
    my $token = $self->{tx};
    croak 'DBD::JawnQL::Backend: commit without an open transaction' unless defined $token;
    $self->{tx} = undef;
    return $self->run_ir({ plan => 'tx_commit', tx => $token });
}

sub rollback {
    my ($self) = @_;
    my $token = $self->{tx};
    croak 'DBD::JawnQL::Backend: rollback without an open transaction' unless defined $token;
    $self->{tx} = undef;
    my $reply = eval { $self->run_ir({ plan => 'tx_rollback', tx => $token }) };
    return $reply;
}

sub in_tx { return defined $_[0]{tx} ? 1 : 0 }

sub DESTROY {
    my ($self) = @_;
    if (defined $self->{tx}) {
        my $token = $self->{tx};
        $self->{tx} = undef;
        eval { $self->run_ir({ plan => 'tx_rollback', tx => $token }) };
    }
    my $dbh = eval { $self->{dbh} };
    eval { $dbh->disconnect } if $dbh;
    return;
}

1;

__END__

=head1 NAME

DBD::JawnQL - DBI driver skeleton for the jawnqld local service

=head1 SYNOPSIS

  my $dbh = DBI->connect('dbi:JawnQL:socket=/run/user/1000/jawnqld.sock',
                         '', '', { RaiseError => 1 });
  $dbh->ping;                              # Auth round-trip
  my $status = $dbh->func('jawnql_status');        # 13 u64 counters, decoded
  my $report = $dbh->func('/var/backups/house.db.bak', 'jawnql_backup');
  $dbh->disconnect;                        # Bye

=head1 DESCRIPTION

Speaks the jawnqld local socket protocol (framing, Hello/Auth
sessions, Status, Backup, Restore, IrQuery, Bye; SVC_* error frames). SQL
statement bodies are not wired on the service yet, so C<do> and
C<prepare> fail with C<SVC_UNSUPPORTED> rather than faking rows;
they gain bodies when the query-core IR opcodes land (slices 3/6/9).
C<DBD::JawnQL::Backend> is the C<JawnOS::DB> run_ir backend over
C<jawnql_ir_query>: canonical-JSON plan bytes in, JSON result out.

DSN: C<socket=PATH> for the owner-only Unix socket, or
C<host=HOST;port=N> for a TCP endpoint. C<name=...> /
C<{jawnql_client_name}> sets the Hello client name.

=cut
