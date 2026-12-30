#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Device.pm lib/JawnOS/Domain/Loader.pm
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
use File::Temp qw(tempfile);
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Device.pm');

package FakeRows;
sub new    { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return $_[0]->{'rows'} }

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
local *subs::db_query = sub { return FakeRows->new([]) };
local *subs::rightNow = sub { return $NOW };
local *subs::log_writer = sub { push @logs, $_[0]; return 1 };
local *subs::random_string_creator = sub { return 'fake-rand-' . (++$rand) };
local *subs::house_key_share_revoke_device = sub { push @shares, $_[0]; return 1 };
# set/clear refresh the jawnqld snapshot best-effort; capture instead of real file I/O.
local *subs::device_shun_export_file = sub { push @exports, [@_]; return { ok => 1 }; };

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
is(scalar @exports, 3, 'every successful shun set/clear refreshes the snapshot');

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

done_testing();
