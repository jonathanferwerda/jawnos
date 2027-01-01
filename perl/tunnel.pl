#!/usr/bin/perl

# tunnel.pl — password-less, NAT-friendly TCP tunnels for JawnOS.
#
# Why this exists: today a tunnel is `sshpass -p <system password> ssh -N -R`
# (subroutines.pl::tunnel_starter), which means every peer's system password
# is stored. This module replaces the SSH data plane with a websocket:
#
#   * one hub (thejunderground.com, reachable) accepts outbound websocket
#     connections from peers that live behind NAT (phone/laptop/desktop/tablet);
#   * a single websocket carries many forwarded TCP connections ("channels");
#   * control frames are JSON text, payload frames are binary with a 4-byte
#     big-endian channel id prefix.
#
# No system password is anywhere in this path. The peer authenticates with the
# app-issued signatorial token it already uses on every manager route.
#
# Roles:
#   hub  — the side with a listening port. A connection to that port opens a
#          channel; the peer dials the local service ("dest").  (hub -> peer)
#   peer — dials the hub, then serves `open` frames by connecting to local dest.
#
# Integration: the hub side is hosted by Manager.pl's websocket route, which
# calls Tunnel::hub_session($c->tx, { signatorial => $s, listen => {...} }).
# The peer side runs as Tunnel::peer_session($url, {...}) under any Mojo loop.

use strict;
use warnings;

BEGIN {
	require File::Basename;
	require Cwd;
	my $dir = Cwd::abs_path(File::Basename::dirname(__FILE__));
	unshift @INC, "$dir/../lib" if $dir && -d "$dir/../lib";
}

package Tunnel;

use Mojo::IOLoop;
use Mojo::UserAgent;
use Mojo::URL;
use Mojo::Server::Daemon;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(secure_compare);
use Digest::SHA qw(hmac_sha256_hex);
use IO::Socket::INET;
use JawnOS::Platform::Ports ();

our $VERSION = '0.1';
our $HUB_LISTEN = {};   # used by the CLI hub app below

my %HUB;                # signatorial => hub session

# A hub host reached by a public name carries a public (Let's Encrypt)
# certificate, so the system store verifies it - the public switch is exactly
# this. A loopback, LAN, local or tailnet name can hold the generated
# self-signed certificate instead, and a peer hub has no shared CA this machine
# can already hold: the house-CA leaf lives on the hub's peer listener (main
# port + 6), not on the wss listener this dials, so it cannot prove this hop.
sub _hub_host_is_public {
  my ($host) = @_;
  return 0 unless defined $host && length $host;
  return 0 if $host =~ /^(?:localhost|::1)$/i;
  return 0 if $host =~ /^\[/;
  return 0 if $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
  return 0 unless $host =~ /\./;
  return 0 if $host =~ /\.(?:local|localhost|localdomain|internal|intranet|lan|home|home\.arpa|ts\.net|tailscale\.net)$/i;
  return 1;
}

sub _hub_allow_self_signed {
  my ($ua) = @_;
  $ua->insecure(1) if $ua;
  return $ua;
}

sub _hub_useragent {
  my ($url) = @_;
  my $ua = Mojo::UserAgent->new;
  $ua->max_response_size(0);
  my $host = eval { Mojo::URL->new($url)->host } || '';
  _hub_allow_self_signed($ua) unless _hub_host_is_public($host);
  return $ua;
}

sub _log {
  my ($fmt, @a) = @_;
  my $line = sprintf("[tunnel $$] $fmt\n", @a);
  warn $line if $ENV{TUNNEL_DEBUG};
  # A file-gated trace for diagnosing a flapping tunnel on a live device without
  # restarting to set TUNNEL_DEBUG: touch /tmp/tunnel_debug_arm and the holder
  # (and hub) append to /tmp/tunnel_debug.log; remove it to go quiet again.
  if (-e '/tmp/tunnel_debug_arm' && open(my $fh, '>>', '/tmp/tunnel_debug.log')) {
    print $fh $line;
    close $fh;
  }
}

sub _txt { my ($ws, $h) = @_; $ws->send({ text   => encode_json($h) }); }
sub _frame_bin { my ($ch, $d) = @_; return pack('N', $ch) . $d; }
sub _bin { my ($ws, $ch, $d) = @_; $ws->send({ binary => _frame_bin($ch, $d) }); }

# ---------------------------------------------------------------------------
# Heartbeat freshness
# ---------------------------------------------------------------------------
# Liveness is the data plane's own beat, not a cross-machine round-trip. The
# peer's holder pings the hub every 15s and stamps a per-hub file on every pong;
# the manager's tunnel checker reads that stamp's age, so "is the tunnel up?" is
# answered locally - and the ping keeps a NAT mapping from silently expiring.
# Keyed by the hub host so a machine with more than one hub keeps one stamp per
# hub. The stamp lives in $HOME, not the app's state dir: that dir is wiped at
# boot and the two sides would then disagree about where the stamp is.
sub alive_file {
  my ($url) = @_;
  my $host = eval { Mojo::URL->new($url)->host } || '';
  $host =~ s/[^A-Za-z0-9.\-]/_/g;
  my $dir = $ENV{HOME} || '/tmp';
  return "$dir/.tunnel_alive_$host";
}

sub touch_alive {
  my ($url, $ports) = @_;
  my $f = alive_file($url);
  # The body is how many listeners the hub bound for us (its last pong), or empty
  # while unknown. A live-but-hollow session (the hub lost our tunnels rows and
  # bound nothing) then reads as "0" and the checker re-requests instead of
  # calling a socket that forwards nowhere connected.
  my $n = (ref $ports eq 'ARRAY') ? scalar(@{$ports}) : '';
  if (open(my $fh, '>', $f)) { print $fh $n; close $fh; }
}

# The hub's listener count from the last pong, or undef while unknown.
sub alive_ports {
  my ($url) = @_;
  my $f = alive_file($url);
  return unless -e $f;
  my $v = do { local $/; open(my $fh, '<', $f) or return; <$fh> };
  return undef unless defined $v && $v =~ /^\d+$/;
  return $v + 0;
}

# Milliseconds since the holder last heard a pong, or undef if it never has.
sub alive_age {
  my ($url) = @_;
  my $f = alive_file($url);
  return unless -e $f;
  my $m = (stat($f))[9];
  return unless $m;
  return (time() - $m) * 1000;
}

# ---------------------------------------------------------------------------
# VPN engine transport (docs/home-vpn-engine.md §7, job 00001315)
# ---------------------------------------------------------------------------
# The house VPN (kernel/crates/j-vpn packets) rides this same signed
# websocket relay as a second channel kind beside forwarded TCP:
#   * binary frames on a reserved channel-id space (high bits 0xF) carry one
#     opaque j-vpn packet each, bounded to VPN_MAX_FRAME_BYTES (j_vpn's
#     MAX_DATA_PACKET_LEN 1660, which covers the 1506-byte handshake packet);
#   * JSON control frames named vpn_* exchange open/close, UDP hole-punch
#     candidates (offer/answer) and pings, each signed with HMAC-SHA256 over
#     the canonical frame using the session's vpn_key - a standard primitive
#     named by algorithm id in the frame, no own cipher;
#   * VPN frames are accepted only on an authenticated roster session
#     (authenticated + roster set by the caller after the signed handshake /
#     peer_verify). An unauthenticated or guest/non-roster session is refused
#     and never gets a VPN channel - and no DNS is relayed at all (owner
#     decision: guests get NO DNS).
#   * raw TCP forwarding (channel ids 1..) is unchanged.
our $VPN_CHANNEL_BASE      = 0xF0000000;
our $VPN_CHANNEL_MASK      = 0xF0000000;
our $VPN_MAX_CHANNELS      = 8;
our $VPN_MAX_FRAME_BYTES   = 1660;
our $VPN_MAX_CANDIDATES    = 8;
our $VPN_RATE_PER_SEC      = 500;
our $VPN_RATE_BURST        = 200;
our $VPN_FRAME_ALG         = 'hmac-sha256';
our $VPN_DIRECT_PROBE_MS   = 5000;
our $VPN_DIRECT_TIMEOUT_MS = 15000;
our $VPN_REPROBE_MS        = 30000;

# Whether a binary 4-byte channel id belongs to the VPN datagram kind rather
# than a forwarded TCP channel.
sub vpn_channel_id {
  my ($ch) = @_;
  return defined $ch && ($ch > 0) && (($ch & $VPN_CHANNEL_MASK) == $VPN_CHANNEL_BASE) ? 1 : 0;
}

# Canonical byte string a VPN control frame's HMAC covers: sorted entries of
# `kind + key_len + ':' + key + value_len + ':' + value` without the signature
# field, where kind is 's' for a scalar and 'j' for JSON-encoded nested data.
# The length prefixes make the encoding unambiguous, so a newline or '=' in a
# value is data and two different field sets can never share one signature.
sub vpn_control_canonical {
  my ($m) = @_;
  my $out = '';
  for my $k (sort keys %{$m}) {
    next if $k eq 'sig';
    my $v = $m->{$k};
    if (ref $v) {
      my $j = encode_json($v);
      $out .= 'j' . length($k) . ':' . $k . length($j) . ':' . $j;
    }
    else {
      my $s = defined $v ? "$v" : '';
      $out .= 's' . length($k) . ':' . $k . length($s) . ':' . $s;
    }
  }
  return $out;
}

sub vpn_control_frame {
  my ($key, $op, %fields) = @_;
  die "vpn_control_frame: need a session key\n" unless defined $key && length $key;
  die "vpn_control_frame: bad op\n" unless defined $op && $op =~ /\Avpn_[a-z0-9_]{1,40}\z/;
  my %m = (%fields, op => $op, alg => $VPN_FRAME_ALG, v => 1);
  delete $m{'sig'};
  $m{'sig'} = hmac_sha256_hex(vpn_control_canonical(\%m), $key);
  return encode_json(\%m);
}

sub vpn_control_parse {
  my ($key, $json) = @_;
  return { ok => 0, error => 'oversize' } if !defined $json || length($json) > 4096;
  my $m = eval { decode_json($json) };
  return { ok => 0, error => 'bad_json' } unless ref $m eq 'HASH';
  my $op = $m->{'op'};
  return { ok => 0, error => 'unknown_op' } unless defined $op && $op =~ /\Avpn_[a-z0-9_]+\z/;
  return { ok => 0, error => 'unsigned' } unless defined $m->{'sig'} && length $m->{'sig'};
  return { ok => 0, error => 'bad_alg' } unless defined $m->{'alg'} && $m->{'alg'} eq $VPN_FRAME_ALG;
  return { ok => 0, error => 'bad_version' } unless defined $m->{'v'} && "$m->{'v'}" eq '1';
  return { ok => 0, error => 'no_key' } unless defined $key && length $key;
  my $want = hmac_sha256_hex(vpn_control_canonical($m), $key);
  return { ok => 0, error => 'bad_signature' } unless secure_compare($want, $m->{'sig'});
  return { ok => 1, op => $op, fields => $m };
}

# One opaque j-vpn packet on VPN channel `sub` (1..VPN_MAX_CHANNELS) as a
# binary relay frame (4-byte channel id + datagram).
sub vpn_datagram_frame {
  my ($sub, $datagram) = @_;
  die "vpn_datagram_frame: bad channel\n" unless defined $sub && $sub =~ /\A[1-9]\d*\z/ && $sub <= $VPN_MAX_CHANNELS;
  die "vpn_datagram_frame: empty datagram\n" unless defined $datagram && length $datagram;
  die "vpn_datagram_frame: oversize\n" if length($datagram) > $VPN_MAX_FRAME_BYTES;
  return _frame_bin($VPN_CHANNEL_BASE | $sub, $datagram);
}

sub vpn_datagram_parse {
  my ($bytes) = @_;
  return { ok => 0, error => 'short' } if !defined $bytes || length($bytes) < 5;
  my $ch = unpack('N', substr($bytes, 0, 4));
  my $payload = substr($bytes, 4);
  return { ok => 0, error => 'not_vpn_channel' } unless vpn_channel_id($ch);
  my $sub = $ch & ~$VPN_CHANNEL_MASK;
  return { ok => 0, error => 'bad_channel' } unless $sub >= 1 && $sub <= $VPN_MAX_CHANNELS;
  return { ok => 0, error => 'empty' } unless length $payload;
  return { ok => 0, error => 'oversize' } if length($payload) > $VPN_MAX_FRAME_BYTES;
  return { ok => 1, channel => $sub, datagram => $payload };
}

sub _vpn_candidates {
  my ($list) = @_;
  return undef unless ref $list eq 'ARRAY';
  my @out;
  for my $c (@{$list}) {
    last if @out >= $VPN_MAX_CANDIDATES;
    next unless ref $c eq 'HASH';
    my $addr = $c->{'addr'};
    my $port = $c->{'port'};
    next unless defined $addr && $addr =~ /\A[A-Za-z0-9.:-]{1,64}\z/;
    next unless defined $port && $port =~ /\A\d{1,5}\z/ && $port >= 1 && $port <= 65535;
    push @out, { addr => $addr, port => $port + 0 };
  }
  return \@out;
}

# Session state for the VPN channel kind: auth/roster gates, bounded channels,
# a token-bucket rate limit and refused-frame accounting.
sub vpn_session_new {
  my (%opts) = @_;
  my $now = $opts{'now'} // 0;
  return {
    authenticated => $opts{'authenticated'} ? 1 : 0,
    roster        => $opts{'roster'} ? 1 : 0,
    key           => $opts{'key'},
    channels      => {},
    frames        => 0,
    refused       => 0,
    tokens        => $VPN_RATE_BURST,
    tokens_at_ms  => $now,
  };
}

my $vpn_gate = sub {
  my ($state, $now) = @_;
  return 'unauthenticated' unless $state->{'authenticated'};
  return 'not_roster' unless $state->{'roster'};
  return 'no_key' unless defined $state->{'key'} && length $state->{'key'};
  my $now_ms = $now // 0;
  my $dt = $now_ms - ($state->{'tokens_at_ms'} // 0);
  if ($dt > 0) {
    my $refill = int($dt * $VPN_RATE_PER_SEC / 1000);
    if ($refill > 0) {
      my $t = ($state->{'tokens'} // 0) + $refill;
      $state->{'tokens'} = $t > $VPN_RATE_BURST ? $VPN_RATE_BURST : $t;
      $state->{'tokens_at_ms'} = $now_ms;
    }
  }
  if (($state->{'tokens'} // 0) <= 0) { return 'rate_limited'; }
  $state->{'tokens'}--;
  return undef;
};

sub vpn_session_accept_control {
  my ($state, $json, $now) = @_;
  $state ||= {};
  my $deny = $vpn_gate->($state, $now);
  if ($deny) { $state->{'refused'}++; return { ok => 0, error => $deny }; }
  my $parsed = vpn_control_parse($state->{'key'}, $json);
  if (!$parsed->{'ok'}) { $state->{'refused'}++; return $parsed; }
  my $op = $parsed->{'op'};
  my $f = $parsed->{'fields'};
  my $ch = $f->{'channel'};
  if ($op eq 'vpn_open') {
    return { ok => 0, error => 'bad_channel' } unless defined $ch && $ch =~ /\A[1-9]\d*\z/ && $ch <= $VPN_MAX_CHANNELS;
    my $n = scalar keys %{$state->{'channels'}};
    if (!$state->{'channels'}{$ch} && $n >= $VPN_MAX_CHANNELS) {
      $state->{'refused'}++;
      return { ok => 0, error => 'too_many_channels' };
    }
    $state->{'channels'}{$ch} = 1;
    $state->{'frames'}++;
    return { ok => 1, action => 'open', channel => $ch + 0 };
  }
  if ($op eq 'vpn_close') {
    return { ok => 0, error => 'unknown_channel' } unless defined $ch && $state->{'channels'}{$ch};
    delete $state->{'channels'}{$ch};
    $state->{'frames'}++;
    return { ok => 1, action => 'close', channel => $ch + 0 };
  }
  if ($op eq 'vpn_offer' || $op eq 'vpn_answer') {
    return { ok => 0, error => 'unknown_channel' } unless defined $ch && $state->{'channels'}{$ch};
    my $cands = _vpn_candidates($f->{'candidates'});
    return { ok => 0, error => 'bad_candidates' } unless defined $cands;
    $state->{'frames'}++;
    return {
      ok => 1,
      action => ($op eq 'vpn_offer' ? 'offer' : 'answer'),
      channel => $ch + 0,
      candidates => $cands,
      transport => (($f->{'transport'} // '') eq 'direct' ? 'direct' : 'relay'),
    };
  }
  if ($op eq 'vpn_ping' || $op eq 'vpn_pong') {
    $state->{'frames'}++;
    return { ok => 1, action => ($op eq 'vpn_ping' ? 'ping' : 'pong'), channel => $ch, path => ($f->{'path'} // 'relay') };
  }
  $state->{'refused'}++;
  return { ok => 0, error => 'unknown_op' };
}

sub vpn_session_accept_datagram {
  my ($state, $bytes, $now) = @_;
  $state ||= {};
  my $deny = $vpn_gate->($state, $now);
  if ($deny) { $state->{'refused'}++; return { ok => 0, error => $deny }; }
  my $parsed = vpn_datagram_parse($bytes);
  if (!$parsed->{'ok'}) { $state->{'refused'}++; return $parsed; }
  if (!$state->{'channels'}{$parsed->{'channel'}}) {
    $state->{'refused'}++;
    return { ok => 0, error => 'unknown_channel' };
  }
  $state->{'frames'}++;
  return { ok => 1, action => 'datagram', channel => $parsed->{'channel'}, datagram => $parsed->{'datagram'} };
}

# The path state machine: relay by default, direct UDP hole punching when both
# peers can reach each other, fall back to the relay on direct loss without
# dropping the session (the job Headscale DERP does today).
sub vpn_path_new {
  my (%opts) = @_;
  my $now = $opts{'now'} // 0;
  return {
    mode           => 'relay',
    direct_ok      => 0,
    nat            => ($opts{'nat'} // 'unknown'),
    probes         => 0,
    last_probe_ms  => undef,
    last_direct_ms => undef,
    last_relay_ms  => $now,
    direct_sent    => 0,
    relay_sent     => 0,
    switched       => 0,
  };
}

sub vpn_path_offer {
  my ($path, $now, $local, $remote, %opts) = @_;
  my $lc = _vpn_candidates($local);
  my $rc = _vpn_candidates($remote);
  return { decision => 'relay', reason => 'no_candidates', path => $path }
    unless $lc && $rc && @{$lc} && @{$rc};
  my $nat = $opts{'nat'} // $path->{'nat'} // 'unknown';
  return { decision => 'relay', reason => 'symmetric_nat', path => $path }
    if $nat eq 'symmetric' || $nat eq 'carrier';
  $path->{'nat'} = $nat;
  $path->{'probes'}++;
  $path->{'last_probe_ms'} = $now;
  my @targets = @{$rc};
  splice(@targets, $VPN_MAX_CANDIDATES) if @targets > $VPN_MAX_CANDIDATES;
  return { decision => 'probe', action => 'vpn_ping_direct', targets => \@targets, path => $path };
}

sub vpn_path_on_pong {
  my ($path, $now, $via) = @_;
  if (defined $via && $via eq 'direct') {
    my $was = $path->{'mode'};
    $path->{'mode'} = 'direct';
    $path->{'direct_ok'} = 1;
    $path->{'last_direct_ms'} = $now;
    $path->{'switched'}++ if $was ne 'direct';
    return { mode => 'direct', switched => ($was ne 'direct' ? 'direct' : undef) };
  }
  $path->{'last_relay_ms'} = $now;
  return { mode => $path->{'mode'}, switched => undef };
}

sub vpn_path_tick {
  my ($path, $now) = @_;
  if ($path->{'mode'} eq 'direct' && defined $path->{'last_direct_ms'}
      && ($now - $path->{'last_direct_ms'}) > $VPN_DIRECT_TIMEOUT_MS) {
    $path->{'mode'} = 'relay';
    $path->{'direct_ok'} = 0;
    $path->{'switched'}++;
    $path->{'last_relay_ms'} = $now;
    return { mode => 'relay', switched => 'relay', reason => 'direct_timeout', keep_session => 1 };
  }
  if ($path->{'mode'} eq 'relay' && !$path->{'direct_ok'}
      && (!defined $path->{'last_probe_ms'} || ($now - $path->{'last_probe_ms'}) >= $VPN_REPROBE_MS)) {
    $path->{'probes'}++;
    $path->{'last_probe_ms'} = $now;
    return { mode => 'relay', action => 'reprobe', reason => 'relay_reprobe', keep_session => 1 };
  }
  return { mode => $path->{'mode'}, action => 'hold' };
}

sub vpn_path_send {
  my ($path, $datagram, $fx) = @_;
  $fx ||= {};
  if ($path->{'mode'} eq 'direct') {
    $path->{'direct_sent'}++;
    $fx->{'direct'}->($datagram) if $fx->{'direct'};
    return { via => 'direct', bytes => length($datagram) };
  }
  $path->{'relay_sent'}++;
  $fx->{'relay'}->($datagram) if $fx->{'relay'};
  return { via => 'relay', bytes => length($datagram) };
}

sub vpn_path_state {
  my ($path) = @_;
  return {
    mode => $path->{'mode'},
    direct_ok => $path->{'direct_ok'} ? 1 : 0,
    probes => $path->{'probes'} // 0,
    direct_sent => $path->{'direct_sent'} // 0,
    relay_sent => $path->{'relay_sent'} // 0,
    nat => $path->{'nat'},
  };
}

# ---------------------------------------------------------------------------
# Hub side
# ---------------------------------------------------------------------------
# hub_session($tx, {
#     signatorial => 'abc',
#     listen      => { name => { source => <hub local port>, dest => <peer port> } },
#     on_listen   => sub { my ($name, $port) = @_; },   # optional, for tests
# })
sub hub_session {
  my ($ws, $opts) = @_;
  my $sig    = $opts->{'signatorial'} || 'anonymous';
  my $listen = $opts->{'listen'} || {};

  # A peer redials after any drop; retire the previous session for this
  # signatorial first so its listeners release the ports before we rebind them.
  if (my $old = $HUB{$sig}) {
    Mojo::IOLoop->remove($old->{'listeners'}{$_}) for keys %{$old->{'listeners'}};
    $_->{'tcp'}->close for values %{$old->{'channels'}};
    delete $HUB{$sig};
  }

  my $session = $HUB{$sig} = {
    ws => $ws, signatorial => $sig, channel_next => 1,
    channels => {}, listeners => {}, last_seen => time(),
    vpn => vpn_session_new(
      authenticated => $opts->{'authenticated'},
      roster => $opts->{'roster'},
      key => $opts->{'vpn_key'},
      now => int(time()*1000),
    ),
  };
  _log('hub session for %s', $sig);

  foreach my $name (sort keys %{$listen}) {
    my $r  = $listen->{$name};
    # A redial can arrive on a different worker while the worker that served
    # the previous session still holds this peer's listening ports. Binding
    # again would log EADDRINUSE into the tree's pty - which ./jawn reads as a
    # dead tree and answers with a whole-server restart. Probe first (same
    # ReuseAddr Mojo uses) and leave a held port to its holder; the peer's own
    # redial retires it. New peers dial the ws port, whose server has one
    # worker, so the retire-and-rebind below always runs in the right process.
    my $free = JawnOS::Platform::Ports::can_bind('127.0.0.1', $r->{'source'});
    unless ($free) {
      _log('hub port %s for %s is held by another worker; leaving it alone', $r->{'source'}, $name);
      next;
    }
    my $id = Mojo::IOLoop->server({ address => '127.0.0.1', port => $r->{'source'} } => sub {
      my ($loop, $stream) = @_;
      my $ch = $session->{'channel_next'}++;
      $session->{'channels'}{$ch} = { tcp => $stream, name => $name, dest => $r->{'dest'} };
      # Hold the socket until the peer has dialled its dest, or the first bytes
      # a client sent land in a channel the peer does not know about yet.
      $stream->stop;
      _log('hub accept %s -> channel %d (peer dest %s)', $name, $ch, $r->{'dest'});
      _txt($ws, { op => 'open', channel => $ch, name => $name, dest => $r->{'dest'} });
      $stream->on(read  => sub { my ($s, $bytes) = @_; _bin($ws, $ch, $bytes); });
      $stream->on(close => sub { _txt($ws, { op => 'close', channel => $ch }); delete $session->{'channels'}{$ch}; });
      $stream->on(error => sub { _txt($ws, { op => 'close', channel => $ch }); delete $session->{'channels'}{$ch}; });
    });
    $session->{'listeners'}{$name} = $id;
    my $bound = Mojo::IOLoop->acceptor($id)->port;
    _log('hub listening on 127.0.0.1:%d for %s', $bound, $name);
    $opts->{'on_listen'}->($name, $bound) if $opts->{'on_listen'};
  }

  $ws->on(text => sub {
    my ($ws, $str) = @_;
    my $m  = eval { decode_json $str } || {};
    my $op = $m->{'op'} // '';
    $session->{'last_seen'} = time();
    if ($op =~ /\Avpn_[a-z0-9_]+\z/) {
      my $res = vpn_session_accept_control($session->{'vpn'}, $str, int(time()*1000));
      if ($res->{'ok'}) {
        my $act = $res->{'action'} // '';
        $opts->{'on_vpn_control'}->($res, $ws)
          if ($act eq 'offer' || $act eq 'answer' || $act eq 'ping' || $act eq 'pong') && $opts->{'on_vpn_control'};
      }
      else {
        _txt($ws, { op => 'vpn_refused', error => $res->{'error'} });
      }
      return;
    }
    if ($op eq 'ping') {
      _txt($ws, { op => 'pong', ports => [ sort keys %{$session->{'listeners'}} ] });
    }
    elsif ($op eq 'ready') {
      my $c = $session->{'channels'}{$m->{'channel'}};
      $c->{'tcp'}->start if $c && $c->{'tcp'};
      _log('peer ready on channel %d', $m->{'channel'});
    }
    elsif ($op eq 'close' && $m->{'channel'}) {
      if (my $c = $session->{'channels'}{$m->{'channel'}}) {
        # The peer's close frame follows the last binary payload. A bare close
        # discards whatever write is still queued - which cut the tail off every
        # large backup served over the tunnel (including the appended
        # encryption-standard marker, so the merge saw a container it could not
        # read). Let the queued bytes drain, then close.
        $c->{'tcp'}->close_gracefully;
        delete $session->{'channels'}{$m->{'channel'}};
      }
    }
  });

  $ws->on(binary => sub {
    my ($ws, $bytes) = @_;
    $session->{'last_seen'} = time();
    return if length $bytes < 4;
    my $ch      = unpack('N', substr($bytes, 0, 4));
    my $payload = substr($bytes, 4);
    if (vpn_channel_id($ch)) {
      my $res = vpn_session_accept_datagram($session->{'vpn'}, $bytes, int(time()*1000));
      if ($res->{'ok'}) {
        $opts->{'on_vpn_datagram'}->($res->{'datagram'}, $res->{'channel'}) if $opts->{'on_vpn_datagram'};
      }
      else {
        _txt($ws, { op => 'vpn_refused', error => $res->{'error'} });
      }
      return;
    }
    my $c = $session->{'channels'}{$ch} or return;
    $c->{'tcp'}->write($payload);
  });

  # Drop a peer whose socket went silent: the peer pings every 15s, so 60s of
  # silence is a half-open death Mojo cannot see, and closing it frees the
  # listeners for the peer's own redial (which the idle timeout would otherwise
  # never prompt).
  my $watchdog;
  $watchdog = Mojo::IOLoop->recurring(30 => sub {
    return unless $HUB{$sig} && $HUB{$sig} == $session;
    if (time() - ($session->{'last_seen'} || time()) > 60) {
      _log('hub session %s silent; dropping', $sig);
      Mojo::IOLoop->remove($watchdog) if $watchdog;
      eval { $ws->finish };
    }
  });

  $ws->on(finish => sub {
    _log('hub session %s down', $sig);
    Mojo::IOLoop->remove($watchdog) if $watchdog;
    Mojo::IOLoop->remove(delete $session->{'listeners'}{$_}) for keys %{$session->{'listeners'}};
    $_->{'tcp'}->close for values %{$session->{'channels'}};
    # Only deregister if we are still the current session for this signatorial;
    # a redial replaces $HUB{$sig} and its own finish will clean up.
    delete $HUB{$sig} if $HUB{$sig} && $HUB{$sig} == $session;
  });
}

# ---------------------------------------------------------------------------
# Peer side
# ---------------------------------------------------------------------------
# peer_session($url, { signatorial => '', token => '', on_ready => sub {...} })
# Runs under the ambient Mojo::IOLoop and reconnects on drop.
sub peer_session {
  my ($url, $opts) = @_;
  my $sig      = $opts->{'signatorial'} || '';
  my %channels;   # channel id => TCP stream to the local service
  my $vpn = vpn_session_new(
    authenticated => (($opts->{'sign'} || $opts->{'authenticated'}) ? 1 : 0),
    roster => (defined $opts->{'roster'} ? $opts->{'roster'} : 1),
    key => $opts->{'vpn_key'},
    now => int(time()*1000),
  );
  my $ua = _hub_useragent($url);

  # sign the ws handshake the way the HTTP peer rail signs its requests, so the
  # hub verifies identity instead of trusting a name alone. The UA's start event
  # passes ($ua, $tx), so the signer must be handed the request, exactly as every
  # HTTP-rail caller does (on(start => sub { ...peer_sign_request($tx->req) })).
  # Handing it the event directly gave it the UA, and $ua->method killed the
  # handshake (and the holder) before a byte was signed.
  if ($opts->{'sign'}) {
    my $sign = $opts->{'sign'};
    $ua->on(start => sub { my ($ua, $tx) = @_; $sign->($tx->req); });
  }

  my $connect;
  $connect = sub {
    _log('peer dialing %s', $url);
    $ua->websocket($url => sub {
      my ($ua, $tx) = @_;
      _log('peer ws callback (is_ws=%d)', $tx->is_websocket ? 1 : 0);
      unless ($tx->is_websocket) {
        my $err = $tx->error || {};
        my $message = $err->{'message'} // 'unknown';
        _log('peer dial failed: %s', $message);
        # A public-looking host that presents the generated self-signed
        # certificate instead: fall back to the lenient rail once, so a peer hub
        # named by such a domain keeps working.
        _hub_allow_self_signed($ua)
          if !$ua->insecure && $message =~ /(?:SSL|certificate|TLS|verify)/i;
        _reconnect($connect);
        return;
      }
      _log('peer connected');
      _txt($tx, { op => 'hello', signatorial => $sig, token => ($opts->{'token'} // '') });
      $opts->{'on_ready'}->($tx) if $opts->{'on_ready'};

      # Heartbeat: a ping every 15s keeps the NAT mapping open and proves the
      # link is live; silence past 40s is a zombie socket (a NAT/idle drop Mojo
      # never notices), so redial. Each pong stamps the freshness file the
      # manager's tunnel checker reads - liveness without a cross-machine ping.
      my $last_pong = time();
      my $hb;
      touch_alive($url);

      $tx->on(text => sub {
        my ($tx, $str) = @_;
        my $m  = eval { decode_json $str } || {};
        my $op = $m->{'op'} // '';
        if ($op eq 'pong') { $last_pong = time(); touch_alive($url, $m->{'ports'}); return; }
        if ($op =~ /\Avpn_[a-z0-9_]+\z/) {
          my $res = vpn_session_accept_control($vpn, $str, int(time()*1000));
          if ($res->{'ok'}) {
            my $act = $res->{'action'} // '';
            $opts->{'on_vpn_control'}->($res, $tx)
              if ($act eq 'offer' || $act eq 'answer' || $act eq 'ping' || $act eq 'pong') && $opts->{'on_vpn_control'};
          }
          else {
            _txt($tx, { op => 'vpn_refused', error => $res->{'error'} });
          }
          return;
        }
        if ($op eq 'open') {
          my $ch = $m->{'channel'};
          Mojo::IOLoop->client({ address => '127.0.0.1', port => $m->{'dest'} } => sub {
            my ($loop, $err, $stream) = @_;
            if ($err || !$stream) { _txt($tx, { op => 'close', channel => $ch }); return; }
            $channels{$ch} = $stream;
            _txt($tx, { op => 'ready', channel => $ch });
            $stream->on(read  => sub { my ($s, $bytes) = @_; _bin($tx, $ch, $bytes); });
            $stream->on(close => sub { _txt($tx, { op => 'close', channel => $ch }); delete $channels{$ch}; });
            $stream->on(error => sub { _txt($tx, { op => 'close', channel => $ch }); delete $channels{$ch}; });
          });
        }
        elsif ($op eq 'close' && $m->{'channel'}) {
          if (my $s = $channels{$m->{'channel'}}) { $s->close_gracefully; delete $channels{$m->{'channel'}}; }
        }
      });

      $tx->on(binary => sub {
        my ($tx, $bytes) = @_;
        return if length $bytes < 4;
        my $ch      = unpack('N', substr($bytes, 0, 4));
        my $payload = substr($bytes, 4);
        if (vpn_channel_id($ch)) {
          my $res = vpn_session_accept_datagram($vpn, $bytes, int(time()*1000));
          if ($res->{'ok'}) {
            $opts->{'on_vpn_datagram'}->($res->{'datagram'}, $res->{'channel'}) if $opts->{'on_vpn_datagram'};
          }
          else {
            _txt($tx, { op => 'vpn_refused', error => $res->{'error'} });
          }
          return;
        }
        $channels{$ch}->write($payload) if $channels{$ch};
      });

      # One teardown, whichever notices first: the socket's own finish, or the
      # heartbeat. A half-open socket (the hub closed but we never saw the FIN)
      # can make the ping write die inside the timer callback, so the send is
      # guarded too - otherwise the recurring timer stops firing and nothing
      # redials until the checker's slow failures path.
      my $closed = 0;
      my $closer = sub {
        return if $closed;
        $closed = 1;
        Mojo::IOLoop->remove($hb) if $hb;
        $hb = undef;
        $_->close for values %channels;
        %channels = ();
        _reconnect($connect);
      };

      $tx->on(finish => sub {
        _log('peer disconnected');
        $closer->();
      });

      $hb = Mojo::IOLoop->recurring(15 => sub {
        # A backup can keep this link busy for minutes. Pongs queue behind the
        # payload, so a 40s silence was a false death and cut every large
        # download mid-stream (the server then saw a short body, which is why
        # its merges kept finding no standard marker). A genuinely dead link is
        # still caught by the hub's own 60s silence watchdog and by the TCP
        # error; this is only the backstop for a zombie socket.
        my $stale = (time() - $last_pong > 300) ? 1 : 0;
        unless ($stale) {
          $stale = 1 unless eval { _txt($tx, { op => 'ping' }); 1 };
        }
        return unless $stale;
        _log('peer heartbeat timeout; redialing');
        eval { $tx->finish };
        $closer->();
      });
    });
  };
  $connect->();
}

sub _reconnect {
  my ($connect) = @_;
  Mojo::IOLoop->timer(3 => sub { $connect->() });
}

# ---------------------------------------------------------------------------
# Standalone hub CLI (for local/remote testing without Manager.pl)
# ---------------------------------------------------------------------------
{
  package Tunnel::Hub::App;
  use Mojo::Base 'Mojolicious', -strict;
  sub startup {
    my $self   = shift;
    my $listen = $Tunnel::HUB_LISTEN || {};
    $self->routes->websocket('/tunnel' => sub {
      my $c = shift;
      $c->rendered(101);   # establish the websocket (see Mojolicious::Controller)
      Tunnel::hub_session($c->tx, {
        signatorial => ($c->param('signatorial') // 'anonymous'),
        listen      => $listen,
      });
    });
  }
}

unless (caller) {
  my $mode = shift @ARGV // '';
  my %arg  = map { my ($k, $v) = split /=/, $_, 2; $k =~ s/^--?//; ($k => $v) } @ARGV;

  if ($mode eq 'peer') {
    my $url = $arg{'url'} or die "usage: tunnel.pl peer --url=ws://host:port/tunnel [--signatorial=...] [--token=...]\n";
    peer_session($url, { signatorial => $arg{'signatorial'}, token => $arg{'token'} });
    Mojo::IOLoop->start;
  }
  elsif ($mode eq 'hub') {
    my $port = $arg{'port'} || 47900;
    my %listen;
    if ($arg{'listen'}) {
      foreach my $spec (split /;/, $arg{'listen'}) {
        my ($name, $source, $dest) = split /:/, $spec;
        $listen{$name} = { source => $source + 0, dest => $dest + 0 } if defined $name && defined $dest;
      }
    }
    $HUB_LISTEN = \%listen;
    my $host = $arg{'host'} || '127.0.0.1';
    # Keep a strong ref: _listen weakens the daemon, so an unbound
    # Mojo::Server::Daemon->new(...)->start is collected and stops listening.
    my $daemon = Mojo::Server::Daemon->new(listen => ["http://$host:$port"], app => Tunnel::Hub::App->new);
    $daemon->start;
    print "hub on $host:$port (listen: ", join(',', map { "$_:$listen{$_}{source}->$listen{$_}{dest}" } sort keys %listen), ")\n";
    Mojo::IOLoop->start;
  }
  else {
    die "usage: tunnel.pl <peer|hub> [...]\n";
  }
}

1;
