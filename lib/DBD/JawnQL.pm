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
};

# queue.rs IR_BODY_VERSION: the IrQuery envelope version.
use constant IR_BODY_VERSION => 1;

use constant PROTOCOL_VERSION => 1;
use constant TOKEN_LEN        => 16;
use constant MAX_PAYLOAD      => 16 * 1024 * 1024;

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
    my $payload = $self->{dbh}->func($json->encode($plan), 'jawnql_ir_query');
    my $out = eval { $json->decode($payload) };
    croak 'DBD::JawnQL::Backend: the jawnqld IR reply is not a JSON object'
        unless ref $out eq 'HASH';
    return $out;
}

sub DESTROY {
    my ($self) = @_;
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
