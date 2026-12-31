#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Device.pm lib/JawnOS/Domain/Crest.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc3.pm lib/JawnOS/Controller/manager_configure3.pm lib/JawnOS/Controller/manager_configure.pm lib/JawnOS/Routes/manager_configure3.pm templates/configure/device_lister/body.html.ep templates/configure/device_lister.html.ep public/js/manager/configure/02_remote_devices.js public/js/manager/security/01_house_key.js perl/help/topics_configure.pl docs/jawnql.md lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/Backup.pm lib/JawnOS/Domain/Key.pm lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Devicews.pm lib/JawnOS/Domain/Tunnel.pm lib/JawnOS/Manager.pm scripts/jawnqld_service.pl
# covers:    jawnql slice 12 / job 00000717 - the reversible lost/stolen device
#            shun: report lost/stolen, strong-identity authority match, expiry,
#            proof-to-clear, no self-clear, LWW row reuse, and the key difference
#            from device_forget: a shun keeps the pairing and house-key share.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(decode_json encode_json);
use File::Temp qw(tempfile tempdir);
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Device.pm');
require(root() . '/lib/JawnOS/Domain/Crest.pm');
require(root() . '/lib/JawnOS/Domain/Sync.pm');
require(root() . '/lib/JawnOS/Domain/Backup.pm');
require(root() . '/lib/JawnOS/Domain/Key.pm');
require(root() . '/lib/JawnOS/Domain/House2.pm');
require(root() . '/lib/JawnOS/Domain/Devicews.pm');
require(root() . '/lib/JawnOS/Domain/Tunnel.pm');

package FakeRows;
sub new    { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return $_[0]->{'rows'} }
sub hash { my $rows = $_[0]->{'rows'}; return $rows && @$rows ? $rows->[0] : undef }

package main;

my $SIG    = 'b' x 32;
my $SIG2   = 'c' x 32;
my $SIG_OLD = 'd' x 32;
my $SIG_TMP = 'e' x 32;
my $PAIRED = 'paired-shun-1';
my $RM_UUID = 'rm-uuid-1';
my $NOW0   = 1_800_000_000_000;

my $NOW = $NOW0;
my (@inserts, @updates, @deletes, @shares, @logs, @exports);
# Capture the real exporter before the mutation tests override it.
my $real_export = \&subs::device_shun_export_file;
my $rand = 0;

my %store = (
    settings => [
        { uuid => 's-other', app => 'music', setting => 'mao', device => 'computer',
          value => encode_json({ x => 'on' }), server_time => 100 },
    ],
    paired_devices => [
        { uuid => $PAIRED, name => 'Phone', status => 'active', person_uuid => 'person-1' },
    ],
    remote_machines => [
        { uuid => $RM_UUID, signatorial => $SIG, hostname => 'LostPhone', fqdn => 'lost.example',
          ip => '10.0.0.9', mac => 'aa:bb:cc:dd:ee:ff', privilege => 'citizen' },
    ],
);

push @{ $store{people} }, { uuid => 'person-1', name => 'Garth', status => 'active' };

no warnings 'redefine';
local *subs::db_select = sub {
    my ($table, $cols, $where) = @_;
    my $rows = $store{$table} || [];
    if (ref $where eq 'HASH' && keys %$where) {
        $rows = [ grep {
            my $r = $_;
            my $ok = 1;
            for my $k (keys %$where) {
                $ok = 0 if (($r->{$k} // '') ne ($where->{$k} // ''));
            }
            $ok;
        } @$rows ];
    }
    return FakeRows->new([ map { { %{$_} } } @$rows ]);
};
local *subs::db_insert = sub {
    my ($table, $row) = @_;
    $row = { %{$row} };
    $row->{'uuid'} //= 'ins-' . (++$rand);
    push @{ $store{$table} }, $row;
    push @inserts, [ $table, $row ];
    return 1;
};
local *subs::db_update = sub {
    my ($table, $set, $where) = @_;
    push @updates, [ $table, $set, $where ];
    for my $r (@{ $store{$table} || [] }) {
        next unless ref $where eq 'HASH';
        my $match = 1;
        for my $k (keys %$where) {
            $match = 0 if (($r->{$k} // '') ne ($where->{$k} // ''));
        }
        if ($match) { $r->{$_} = $set->{$_} for keys %{$set}; }
    }
    return 1;
};
local *subs::db_delete = sub {
    my ($table, $where) = @_;
    push @deletes, [ $table, $where ];
    if (ref $where eq 'HASH') {
        my @keep;
        for my $r (@{ $store{$table} || [] }) {
            my $match = 1;
            for my $k (keys %$where) {
                $match = 0 if (($r->{$k} // '') ne ($where->{$k} // ''));
            }
            push @keep, $r unless $match;
        }
        $store{$table} = \@keep;
    }
    return 1;
};
local *subs::db_query = sub {
    my ($sql, @args) = @_;
    if (($sql // '') =~ /select status from paired_devices where uuid = \?/) {
        my @rows = grep { ($_->{'uuid'} // '') eq ($args[0] // '') } @{ $store{paired_devices} || [] };
        return FakeRows->new([ map { { status => $_->{'status'} } } @rows ]);
    }
    if (($sql // '') =~ /select status from people where uuid = \?/) {
        my @rows = grep { ($_->{'uuid'} // '') eq ($args[0] // '') } @{ $store{people} || [] };
        return FakeRows->new([ map { { status => $_->{'status'} } } @rows ]);
    }
    return FakeRows->new([]);
};
local *subs::rightNow = sub { return $NOW };
local *subs::log_writer = sub { push @logs, $_[0]; return 1 };
local *subs::random_string_creator = sub { return 'fake-rand-' . (++$rand) };
local *subs::house_key_share_revoke_device = sub { push @shares, $_[0]; return 1 };
# set/clear refresh the jawnqld snapshot best-effort; capture instead of real file I/O.
local *subs::device_shun_export_file = sub { push @exports, [@_]; return { ok => 1 }; };

# --- session gate authority ---------------------------------------------------
ok(subs::device_active($PAIRED), 'an unshunned active device is active to the session gate');
ok(subs::session_principal_active('person-1', $PAIRED), 'an unshunned session is principal-active');

# --- report lost -------------------------------------------------------------
my $set = subs::device_shun_set({
    state => 'lost',
    paired_uuid => $PAIRED,
    signatorial => $SIG,
    peer_uuid => $RM_UUID,
    hostname => 'LostPhone', fqdn => 'lost.example',
    mac => 'aa:bb:cc:dd:ee:ff', ip => '10.0.0.9',
    reason => 'left it in the taxi',
    actor => 'person-1', actor_name => 'Garth', source => 'configure_dev',
});
ok($set && $set->{'ok'}, 'report lost returns ok');
is($set->{'state'}, 'lost', 'state is lost');
is($set->{'revision'}, 1, 'first revision is 1');
is(scalar @inserts, 1, 'one settings row inserted');
is($inserts[0][0], 'settings', 'insert is into settings');
my $ins_row = $inserts[0][1];
is($ins_row->{'app'}, '__president', 'shun row is __president');
is($ins_row->{'setting'}, 'device_shun', 'shun row setting key');
is($ins_row->{'device'}, $PAIRED, 'row keyed by paired uuid');
my $rec = decode_json($ins_row->{'value'});
is($rec->{'state'}, 'lost', 'stored record state lost');
is($rec->{'paired_uuid'}, $PAIRED, 'stored paired uuid');
is($rec->{'signatorial'}, $SIG, 'stored signatorial');
is($rec->{'reason'}, 'left it in the taxi', 'reason stored');
is($rec->{'actor_name'}, 'Garth', 'actor stored');
ok($rec->{'created_at'} && $rec->{'updated_at'}, 'timestamps stored');

# A shun is reversible and non-destructive: unlike device_forget it must not
# delete the pairing, padlock rows or revoke the house-key share.
is(scalar @deletes, 0, 'shun deletes nothing (pairing/keys kept for return)');
is(scalar @shares, 0, 'shun does not revoke the house-key share');
is(scalar @{ $store{paired_devices} }, 1, 'paired device row still present');
ok(!(grep { $_->[0] eq 'security' } @deletes), 'no padlock/security rows removed');

# --- authority match ----------------------------------------------------------
ok(subs::device_identity_shunned(signatorial => $SIG), 'shunned signatorial is matched');
my $hit2 = subs::device_identity_shunned(paired_uuid => $PAIRED);
ok($hit2 && $hit2->{'state'} eq 'lost', 'paired uuid matches the active shun');
ok(subs::device_identity_shunned(uuid => $RM_UUID), 'remote/machine uuid matches');
ok(!subs::device_identity_shunned(signatorial => $SIG2), 'an unrelated signatorial is not shunned');
ok(!subs::device_identity_shunned(hostname => 'LostPhone'),
    'hostname alone is not a strong match (mutable/shared id)');
ok(!subs::device_active($PAIRED), 'a shunned device is inactive to the session gate');
ok(!subs::session_principal_active('person-1', $PAIRED), 'a session on a shunned device is refused');

# --- stolen escalation reuses the row and bumps revision ----------------------
my $stolen = subs::device_shun_set({
    state => 'stolen', paired_uuid => $PAIRED, signatorial => $SIG,
    reason => 'confirmed stolen', actor => 'person-1', actor_name => 'Garth',
});
ok($stolen->{'ok'} && $stolen->{'state'} eq 'stolen', 're-report as stolen updates state');
is($stolen->{'revision'}, 2, 'revision increments on the same row');
is(scalar @inserts, 1, 'no duplicate row: existing shun row reused (LWW)');
is(scalar @updates, 1, 'the existing row is updated');
my $hit_stolen = subs::device_identity_shunned(signatorial => $SIG);
is($hit_stolen->{'state'}, 'stolen', 'authority now reports stolen');

# a later report naming only another strong identity reuses the same row
my $by_peer = subs::device_shun_set({
    state => 'stolen', peer_uuid => $RM_UUID, reason => 'matched by machine uuid',
});
ok($by_peer->{'ok'}, 'report by a strong peer uuid accepts');
is($by_peer->{'revision'}, 3, 'reuse by strong peer uuid bumps the same row');
is($by_peer->{'paired_uuid'}, $PAIRED, 'existing paired uuid preserved when the later report names only the machine');
is(scalar @inserts, 1, 'no second shun row for the same identity');
is(scalar @updates, 2, 'the same row is updated again');

# --- expiry -------------------------------------------------------------------
push @{ $store{settings} }, {
    uuid => 's-expired', app => '__president', setting => 'device_shun', device => 'paired-old',
    server_time => $NOW0 - 1000,
    value => encode_json({ state => 'lost', paired_uuid => 'paired-old', signatorial => $SIG_OLD,
        identities => { paired_uuid => 'paired-old', signatorial => $SIG_OLD },
        expires_at => $NOW0 - 100, created_at => $NOW0 - 1000, updated_at => $NOW0 - 1000, revision => 1 }),
};
ok(!subs::device_identity_shunned(signatorial => $SIG_OLD), 'an expired shun is not active');

push @{ $store{settings} }, {
    uuid => 's-temp', app => '__president', setting => 'device_shun', device => 'paired-temp',
    server_time => $NOW0,
    value => encode_json({ state => 'lost', paired_uuid => 'paired-temp', signatorial => $SIG_TMP,
        identities => { paired_uuid => 'paired-temp', signatorial => $SIG_TMP },
        expires_at => $NOW0 + 60_000, created_at => $NOW0, updated_at => $NOW0, revision => 1 }),
};
ok(subs::device_identity_shunned(signatorial => $SIG_TMP), 'an unexpired temporary shun is active');

# --- clear requires proof + a person ------------------------------------------
my $no_proof = subs::device_shun_clear({ paired_uuid => $PAIRED, signatorial => $SIG });
ok(!$no_proof->{'ok'} && $no_proof->{'need_biometric'}, 'clear without proof is refused (need_biometric)');
my $no_actor = subs::device_shun_clear({ proof => 1, paired_uuid => $PAIRED, signatorial => $SIG });
ok(!$no_actor->{'ok'}, 'clear without a signed-in person is refused');

# a shunned device cannot clear its own shun
my $self_clear = subs::device_shun_clear({
    proof => 1, actor_person => 'person-1', actor_name => 'Garth',
    actor_device_uuid => $PAIRED, paired_uuid => $PAIRED, signatorial => $SIG,
});
ok(!$self_clear->{'ok'} && ($self_clear->{'error'} // '') =~ /cannot clear its own/,
    'self-clear by the shunned device is refused');

# --- clear with proof restores service ---------------------------------------
my $cleared = subs::device_shun_clear({
    proof => 1, actor_person => 'person-1', actor_name => 'Garth',
    paired_uuid => $PAIRED, signatorial => $SIG,
});
ok($cleared && $cleared->{'ok'} && $cleared->{'cleared'}, 'clear with proof succeeds');
is($cleared->{'record'}->{'state'}, 'cleared', 'record marked cleared');
ok(subs::device_active($PAIRED), 'after clear the device is active to the session gate again');
ok(subs::session_principal_active('person-1', $PAIRED), 'after clear the session is principal-active again');
ok($cleared->{'record'}->{'cleared_at'} && $cleared->{'record'}->{'cleared_by'} eq 'person-1',
    'clear audit fields recorded');
ok(!subs::device_identity_shunned(signatorial => $SIG),
    'after clear the identity is no longer shunned (reconciled)');
is(scalar @inserts, 1, 'clear updates the same row, no new insert');

# --- audit events -------------------------------------------------------------
my $joined = join("\n", @logs);
like($joined, qr/device shun set: state=lost/, 'lost report audited');
like($joined, qr/device shun set: state=stolen/, 'stolen report audited');
like($joined, qr/device shun clear/, 'clear audited');

# --- jawnqld snapshot export (jawnql-service v0.1.7945 --shun-file) ----------
is(scalar @exports, 4, 'every successful shun set/clear refreshes the snapshot');

is(subs::device_shun_state_path(),
    (($ENV{XDG_STATE_HOME} && length $ENV{XDG_STATE_HOME})
        ? $ENV{XDG_STATE_HOME}
        : ($ENV{HOME} . '/.local/state')) . '/jawnos/device_shun.list',
    'default snapshot state path under XDG/state jawnos');
{
    local $ENV{XDG_STATE_HOME} = '/tmp/jawnos-xdg-test';
    is(subs::device_shun_state_path(), '/tmp/jawnos-xdg-test/jawnos/device_shun.list',
        'XDG_STATE_HOME overrides the state base');
}

my ($fh, $temp_path) = tempfile(UNLINK => 1);
close $fh;
my $export = $real_export->($temp_path);
ok($export && $export->{'ok'}, 'real export writes the snapshot file') or diag explain $export;
my $content = do {
    open(my $rf, '<:encoding(UTF-8)', $temp_path) or die "read $temp_path: $!";
    local $/;
    <$rf>;
};
like($content, qr/^#/m, 'snapshot has a comment header');
like($content, qr/\Q$SIG_TMP\E/, 'active unexpired shun signatorial exported');
like($content, qr/paired-temp/, 'active paired uuid exported');
unlike($content, qr/\Q$SIG\E/, 'cleared identity not exported');
unlike($content, qr/\Q$SIG_OLD\E/, 'expired identity not exported');
my @vals = grep { !/^#/ && /\S/ } split /\n/, $content;
ok((grep { $_ eq $SIG_TMP } @vals), 'active signatorial is a bare one-per-line value');
is($export->{'count'}, scalar @vals, 'export count matches non-comment lines');

# --- jawnqld service launcher: eager export + --shun-file wiring (job 00000891)
{
    # The launcher must write the real snapshot; the file-scope stub above only
    # captures the set/clear refreshes.
    local *subs::device_shun_export_file = $real_export;
    my $tmpdir = tempdir(CLEANUP => 1);
    local $ENV{XDG_STATE_HOME} = $tmpdir;
    local $ENV{JAWNQLD_BIN} = '/opt/jawnql/bin/jawnqld';
    my $root = root();
    {
        local $@;
        my $loaded = do "$root/scripts/jawnqld_service.pl";
        ok($loaded, 'the jawnqld service launcher loads') or diag "load error: $@";
    }
    ok(defined &jawnqld_service_main, 'the launcher defines jawnqld_service_main');

    my $out = '';
    {
        open(my $fh, '>', \$out) or die "capture: $!";
        local *STDOUT = $fh;
        jawnqld_service_main('--print-launch', '--db', '/tmp/jawnos-test.db',
            '--key-file', '/tmp/jawnos-test.key', '--socket', '/tmp/jawnql-test.sock');
    }
    my $cmd = decode_json($out);
    is($cmd->[0], '/opt/jawnql/bin/jawnqld', 'the launcher execs the configured jawnqld binary');
    is_deeply([ @$cmd[-2, -1] ], [ '--shun-file', "$tmpdir/jawnos/device_shun.list" ],
        'the jawnqld launch passes --shun-file with the Device.pm state path');
    is(scalar(grep { $_ eq '--shun-file' } @$cmd), 1, '--shun-file is passed exactly once');
    ok(-f "$tmpdir/jawnos/device_shun.list", 'the launcher eagerly wrote the shun snapshot at start');
    my $snapshot = do {
        open(my $rf, '<:encoding(UTF-8)', "$tmpdir/jawnos/device_shun.list") or die "read snapshot: $!";
        local $/;
        <$rf>;
    };
    like($snapshot // '', qr/\Q$SIG_TMP\E/, 'the eager snapshot carries the active unexpired shun');
    unlike($snapshot // '', qr/\Q$SIG\E/, 'the eager snapshot leaves cleared identities out');

    # A caller-supplied --shun-file is kept and used as the export target.
    my $custom = "$tmpdir/custom-shun.list";
    my $out2 = '';
    {
        open(my $fh, '>', \$out2) or die "capture: $!";
        local *STDOUT = $fh;
        jawnqld_service_main('--print-launch', '--db', '/tmp/jawnos-test.db',
            '--key-file', '/tmp/jawnos-test.key', '--shun-file', $custom);
    }
    my $cmd2 = decode_json($out2);
    is(scalar(grep { $_ eq '--shun-file' } @$cmd2), 1, 'a caller --shun-file is not duplicated');
    is($cmd2->[-1], $custom, 'the caller --shun-file is the last argument');
    ok(-f $custom, 'the caller --shun-file path is the eager export target');

    # Manager boot hook: the per-worker once hook eagerly regenerates the snapshot.
    my $manager = '';
    {
        open(my $mf, '<', "$root/lib/JawnOS/Manager.pm") or die "read Manager.pm: $!";
        local $/;
        $manager = <$mf>;
        close $mf;
    }
    like($manager, qr/\$Manager::schema_checked\b.*?device_shun_export_file\b/s,
        'manager start eagerly regenerates the device shun snapshot');
}

# --- ticket and websocket gate: the session gate refuses a shunned device ----
# Part33 authentication_passer restores the websocket session with ws_plain_auth
# for /manager/ws, /mail/ws and /observer/ws before the gate reads it, and the
# gate denies an approved session whose device is no longer active — which
# device_active() makes false for an active shun.
{
    my $part33 = '';
    {
        open(my $pf, '<', root() . '/lib/JawnOS/Manager/Part33.pm') or die "read Part33.pm: $!";
        local $/;
        $part33 = <$pf>;
        close $pf;
    }
    like($part33, qr{/\(\?:mail\|manager\|observer\)/ws\\z}, 'the session gate recognises the mail/manager/observer websocket routes');
    like($part33, qr/ws_plain_auth\(\$c\)/, 'the websocket routes restore the session before the gate reads it');
    like($part33, qr/session_principal_active\(\$person_uuid, \$device_uuid\)/, 'the gate checks session_principal_active (device_active -> shun)');
    like($part33, qr/\$authentication = 'revoked'/, 'an inactive principal (shunned device) is revoked');
}

# --- Configure Dev lost/stolen actions, routes, template, JS and help --------
# Job 00000791: the Dev panel's Report lost / Report stolen / Clear shun and
# the stolen -> Revoke permanently / Rotate house key escalation, with the
# fingerprint proof (security_action_open) and the honest offline-copy note.
{
    require Mojolicious;
    require Mojo::Transaction::HTTP;
    require "$FindBin::Bin/../lib/JawnOS/Controller/manager_configure3.pm";
    push @{ $store{paired_devices} }, {
        uuid => 'paired-ui-1', name => 'UI Phone', status => 'active',
        person_uuid => 'person-1', kind => 'phone',
    };
    push @{ $store{people} }, { uuid => 'person-1', name => 'Garth', status => 'active' };

    my $proof = 0;
    my @forgotten;
    no warnings 'redefine';
    local *Manager::security_action_open = sub { return $proof ? 1 : 0 };
    local *subs::device_forget = sub { push @forgotten, $_[0]; return 1 };

    my $fake_app;
    my @kept;
    my $controller = sub {
        my ($path, %q) = @_;
        $fake_app ||= Mojolicious->new(quiet => 1, secrets => [ 'test-secret' ]);
        my $tx = Mojo::Transaction::HTTP->new;
        $tx->req->method('POST');
        $tx->req->url->path($path);
        $tx->req->url->query(\%q);
        my $c = $fake_app->build_controller($tx);
        $c->session(authentication => 'approved', privilege => 'citizen',
            person_uuid => 'person-1', device_uuid => 'other-dev');
        push @kept, $c, $tx;
        return $c;
    };

    my $no_proof = $controller->('/manager/configure/device_shun', uuid => 'paired-ui-1', state => 'lost');
    Manager::action_99991($no_proof);
    my $np = $no_proof->tx->res->json || {};
    ok(!$np->{'ok'} && $np->{'need_biometric'}, 'report lost asks for the fresh security proof');

    $proof = 1;
    my $lost = $controller->('/manager/configure/device_shun', uuid => 'paired-ui-1',
        state => 'lost', note => 'left on the bus', expires_days => '7');
    Manager::action_99991($lost);
    my $lj = $lost->tx->res->json || {};
    ok($lj->{'ok'} && $lj->{'state'} eq 'lost', 'report lost writes the shun record');
    is($lj->{'record'}{'reason'}, 'left on the bus', 'the note is kept in the record');
    ok(($lj->{'record'}{'expires_at'} || 0) > $NOW, 'the optional expiry is stored');
    ok(subs::device_identity_shunned(paired_uuid => 'paired-ui-1'), 'the reported device is shunned by paired uuid');

    my $cleared = $controller->('/manager/configure/device_shun_clear', uuid => 'paired-ui-1');
    Manager::action_99992($cleared);
    my $cj = $cleared->tx->res->json || {};
    ok($cj->{'ok'} && $cj->{'cleared'}, 'clear shun restores the device after proof');
    ok(!subs::device_identity_shunned(paired_uuid => 'paired-ui-1'), 'the cleared identity reconciles normally');

    my $not_stolen = $controller->('/manager/configure/device_shun_revoke', uuid => 'paired-ui-1');
    Manager::action_99993($not_stolen);
    my $ns = $not_stolen->tx->res->json || {};
    ok(!$ns->{'ok'}, 'revoking a device that was not reported stolen is refused');

    $controller->('/manager/configure/device_shun', uuid => 'paired-ui-1', state => 'stolen');
    my $stale = $controller->('/manager/configure/device_shun', uuid => 'paired-ui-1', state => 'stolen');
    Manager::action_99991($stale);
    my $rev = $controller->('/manager/configure/device_shun_revoke', uuid => 'paired-ui-1');
    Manager::action_99993($rev);
    my $rj = $rev->tx->res->json || {};
    ok($rj->{'ok'}, 'stolen escalation revokes permanently after proof');
    ok(scalar @forgotten == 1 && ($forgotten[0]{'paired_uuid'} // '') eq 'paired-ui-1',
        'the escalation calls device_forget for the paired device');

    my $root = root();
    my $read = sub { my ($p) = @_; open(my $f, '<', $p) or die "read $p: $!"; local $/; return <$f>; };
    my $routes = $read->("$root/lib/JawnOS/Routes/manager_configure3.pm");
    like($routes, qr{\[99991, 'post', '/manager/configure/device_shun', 'action_99991'\]}, 'device_shun route row');
    like($routes, qr{\[99992, 'post', '/manager/configure/device_shun_clear', 'action_99992'\]}, 'device_shun_clear route row');
    like($routes, qr{\[99993, 'post', '/manager/configure/device_shun_revoke', 'action_99993'\]}, 'device_shun_revoke route row');

    my $body = $read->("$root/templates/configure/device_lister/body.html.ep");
    like($body, qr{id="device_shun_card"}, 'the Dev panel draws the lost/stolen card');
    like($body, qr{ui\('Clear shun'\)}, 'Clear shun control stays on the Dev shun list');
    like($body, qr{ui\('Revoke permanently'\)}, 'stolen escalation: Revoke permanently');
    unlike($body, qr{paired_devices}, 'the Dev panel no longer renders the huge paired browser list');
    like($body, qr{cannot erase the local offline copy}, 'honest offline-copy disclosure on screen');

    my $net = $read->("$root/templates/apps/network.html.ep");
    like($net, qr{network_remote_shun}, 'the Network Remote Machines list has report lost/stolen controls');
    like($net, qr{ui\('Report lost'\)}, 'Report lost control on the remote machine row');
    like($net, qr{ui\('Report stolen'\)}, 'Report stolen control on the remote machine row');
    like($net, qr{network_remote_shun_clear}, 'Clear shun control shows when the machine is shunned');
    like($net, qr{device_shun_list}, 'the remote list reads the active shun records');

    my $netjs = $read->("$root/public/js/manager/network/02_tabs_bluetooth_remote.js");
    like($netjs, qr{/manager/configure/device_shun'}, 'Network JS posts report lost/stolen');
    like($netjs, qr{/manager/configure/device_shun_clear'}, 'Network JS posts clear shun');

    my $js = $read->("$root/public/js/manager/configure/02_remote_devices.js");
    like($js, qr{/manager/configure/device_shun'}, 'JS posts report lost/stolen');
    like($js, qr{/manager/configure/device_shun_clear'}, 'JS posts clear shun');
    like($js, qr{/manager/configure/device_shun_revoke'}, 'JS posts the stolen revoke escalation');
    like($js, qr{/manager/security/rotate_key'}, 'JS posts the house-key rotation escalation');

    my $house = $read->("$root/public/js/manager/security/01_house_key.js");
    like($house, qr{var guarded_configure = /\^\\/manager\\/configure\\/device_shun/}, 'the fingerprint replay covers the configure shun routes');

    my $help = $read->("$root/perl/help/topics_configure.pl");
    like($help, qr{Lost or stolen devices}, 'Configure help explains the lost/stolen card');
    like($help, qr{Network app}, 'Configure help points to the Network app Remote Machines list');
    like($help, qr{cannot erase the local offline copy}, 'help repeats the honest offline-copy limit');
}

# --- enforcement gates (job 00000840) ---------------------------------------
# The active temporary shun ($SIG_TMP / paired-temp) must be refused by the
# in-process sync, key-share, websocket, peer-TLS and hub-role gates.
my $key_push = subs::key_push_one({ signatorial => $SIG_TMP, uuid => 'rm-temp', manager => 'https://peer.example' }, 'proved');
ok(ref $key_push eq 'HASH' && !$key_push->{'ok'} && ($key_push->{'error'} // '') eq 'shunned',
	'key_push_one refuses a shunned peer before dialling');
my ($rel_ok, $rel_why) = subs::house_key_share_release_add('req-1', 'paired-temp', 1, 'blob');
is($rel_ok, 0, 'house_key_share_release_add refuses a shunned device');
is($rel_why, 'shunned', 'key-share refusal names the shun');
{
	local $gb::vault_pull_error = '';
	my $pulled = subs::vault_pull_one({ signatorial => $SIG_TMP, manager => 'https://peer.example', uuid => 'rm-temp' }, 'seal');
	ok(!defined $pulled, 'vault_pull_one refuses a shunned peer before TLS');
	like($gb::vault_pull_error // '', qr/shunned/, 'peer-TLS refusal names the shun');
}
ok(!defined subs::device_ws_attach({ chip_id => 'chip-shun', signatorial => $SIG_TMP, edt => 'test' }),
	'device_ws_attach refuses a shunned identity');
is(subs::device_ws_command({ chip_id => 'chip-shun', signatorial => $SIG_TMP }), 0,
	'device_ws_command refuses a shunned identity');
ok(!defined subs::tunnel_peer_connect($SIG_TMP), 'tunnel_peer_connect refuses a shunned peer');
ok(!defined subs::tunnel_peer_enrol($SIG_TMP), 'tunnel_peer_enrol refuses a shunned peer');
my $peers = [
	{ signatorial => $SIG_TMP, uuid => 'rm-temp', connection => 'active' },
	{ signatorial => $SIG, uuid => $RM_UUID, connection => 'active' },
];
my $ordered = subs::sync_peer_order($peers, {});
is(scalar @$ordered, 1, 'sync_peer_order drops the shunned peer');
is($ordered->[0]{signatorial}, $SIG, 'the non-shunned peer stays in the sync order');
# A saved hub that is shunned is released (hub-role refusal).
push @{ $store{remote_machines} }, { uuid => 'rm-temp', signatorial => $SIG_TMP, connection => 'active' };
my @hub_sets;
{
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $SIG_TMP if ref $q eq 'HASH' && ($q->{'setting'} // '') eq 'sync_hub';
		return '';
	};
	local *subs::setting_setter = sub { push @hub_sets, [ $_[0] ]; return 1 };
	local *subs::cache_set = sub { return 1 };
	my $kick = subs::sync_kick({ only_if_stalled => 0, no_nudge => 1 });
	like($kick // '', qr/shunned hub released/, 'sync_kick releases a shunned saved hub');
	ok((grep { ref $_->[0] eq 'HASH' && ($_->[0]->{'setting'} // '') eq 'sync_hub' && ($_->[0]->{'value'} // 'x') eq '' } @hub_sets),
		'sync_hub setting cleared for the shunned hub');
}
# --- clear restores every gate -------------------------------------------------
my $temp_clear = subs::device_shun_clear({
	proof => 1, actor_person => 'person-1', actor_name => 'Garth',
	paired_uuid => 'paired-temp', signatorial => $SIG_TMP,
});
ok($temp_clear && $temp_clear->{'ok'}, 'clear the temporary shun');
ok(defined subs::device_ws_attach({ chip_id => 'chip-temp', signatorial => $SIG_TMP, edt => 'test' }),
	'after clear the websocket attach is allowed again');
my ($after_ok, $after_why) = subs::house_key_share_release_add('req-2', 'paired-temp', 1, 'blob');
ok($after_why ne 'shunned', 'after clear key-share release passes the shun gate');
my $ordered2 = subs::sync_peer_order($peers, {});
is(scalar @$ordered2, 2, 'after clear the peer returns to the sync order');

# --- HTTP handler early shun 403 (job 00000717 remainder) --------------------
{
    require Mojolicious;
    require Mojo::Transaction::HTTP;
    require "$FindBin::Bin/../lib/JawnOS/Controller/manager_misc3.pm";
    my $sig_h = 'f' x 32;
    push @{ $store{remote_machines} }, {
        uuid => 'rm-handler', signatorial => $sig_h, pubkey => 'pk-handler',
        mac => '00:11:22:33:44:55', hostname => 'HandlerPeer', privilege => 'citizen',
    };
    my $shun_h = subs::device_shun_set({
        state => 'stolen', paired_uuid => 'paired-handler', signatorial => $sig_h,
        peer_uuid => 'rm-handler', reason => 'handler gate test', actor => 'person-1',
    });
    ok($shun_h && $shun_h->{'ok'}, 'handler test peer shun recorded');
    my $shun_s = subs::device_shun_set({
        state => 'lost', paired_uuid => 'paired-handler-session', reason => 'session handler gate',
    });
    ok($shun_s && $shun_s->{'ok'}, 'handler test session shun recorded');

    no warnings 'redefine';
    local *subs::peer_verify = sub { return 1 };
    local *subs::peer_allows = sub { return 1 };
    local *subs::setting_grabber = sub { return 'no' };

    my $fake_app;
    my @kept;
    my $controller = sub {
        my ($path, %q) = @_;
        my %session = %{ delete $q{'__session'} || {} };
        $fake_app ||= Mojolicious->new(quiet => 1, secrets => [ 'test-secret' ]);
        my $tx = Mojo::Transaction::HTTP->new;
        $tx->req->method('GET');
        $tx->req->url->path($path);
        $tx->req->url->query(\%q);
        my $c = $fake_app->build_controller($tx);
        $c->session(%session) if keys %session;
        push @kept, $c, $tx;
        return $c;
    };

    my $c_vault = $controller->('/manager/vault_share', signatorial => $sig_h);
    Manager::action_9883($c_vault);
    is($c_vault->tx->res->code, 403, 'vault_share refuses a shunned peer with an early 403');
    my $c_key = $controller->('/manager/key_push', signatorial => $sig_h);
    Manager::action_9920($c_key);
    is($c_key->tx->res->code, 403, 'key_push refuses a shunned peer with an early 403');

    my @rails = (
        [ '/manager/sync_rows', \&Manager::action_11014, 'sync_rows' ],
        [ '/manager/sync_tombstones', \&Manager::action_11091, 'sync_tombstones' ],
        [ '/manager/sync_buckets', \&Manager::action_11111, 'sync_buckets' ],
    );
    for my $r (@rails) {
        my ($path, $fn, $name) = @$r;
        my $c = $controller->($path, signatorial => $sig_h);
        $fn->($c);
        is($c->tx->res->code, 403, "$name refuses a shunned peer with an early 403");
    }
    for my $r (@rails) {
        my ($path, $fn, $name) = @$r;
        my $c = $controller->($path, __session => {
            authentication => 'approved', privilege => 'citizen', source => 'device',
            device_uuid => 'paired-handler-session', person_uuid => 'person-1',
        });
        $fn->($c);
        is($c->tx->res->code, 403, "$name refuses a shunned session device with an early 403");
    }
    my $hl = join("\n", @logs);
    like($hl, qr/vault_share refused: peer is shunned/, 'vault_share shun refusal logged');
    like($hl, qr/key_push refused: peer is shunned/, 'key_push shun refusal logged');
    like($hl, qr/sync_rows refused: peer is shunned/, 'sync_rows peer shun refusal logged');
    like($hl, qr/sync_rows refused: device is shunned/, 'sync_rows session shun refusal logged');

    subs::device_shun_clear({ proof => 1, actor_person => 'person-1', actor_name => 'Garth',
        paired_uuid => 'paired-handler', signatorial => $sig_h });
    my $c_vault_ok = $controller->('/manager/vault_share', signatorial => $sig_h);
    Manager::action_9883($c_vault_ok);
    my $vj = $c_vault_ok->tx->res->json || {};
    ok(($c_vault_ok->tx->res->code || 0) != 403 && !$vj->{'ok'},
        'cleared vault_share passes the shun gate to its sharing-off answer');
    local *subs::suds_grabber = sub { return undef };
    my $c_key_ok = $controller->('/manager/key_push', signatorial => $sig_h);
    Manager::action_9920($c_key_ok);
    my $kj = $c_key_ok->tx->res->json || {};
    ok(($c_key_ok->tx->res->code || 0) != 403 && ($kj->{'error'} // '') eq 'no key here',
        'cleared key_push passes the shun gate to its no-key answer');
}

done_testing();
