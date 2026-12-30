# tests-for: lib/JawnOS/Domain/House2.pm lib/JawnOS/Domain/Tunnel.pm
# covers:    JawnQL decision 11 role mapping (server/hub/member/leaf) and decision 7 dynamic hub ranking/selection, including roster facts, last-month disconnect counts, reachability and self fallback.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $NOW = 1_800_000_000_000;
my $MONTH = 30 * 24 * 60 * 60 * 1000;

# --- role assignment -------------------------------------------------------

is(subs::house_role_assign({
    is_server => 1, always_on => 0, mains_powered => 0, battery_only => 0,
}), 'server', 'a server-class node is the server role');

is(subs::house_role_assign({
    is_server => 0, always_on => 1, mains_powered => 1, battery_only => 0,
}), 'hub', 'an always-on mains machine is a hub');

is(subs::house_role_assign({
    is_server => 0, always_on => 1, mains_powered => 0, battery_only => 0,
}), 'member', 'an always-on battery machine is not a hub');

is(subs::house_role_assign({
    is_server => 0, always_on => 0, mains_powered => 0, battery_only => 1,
}), 'leaf', 'a battery-only phone is a leaf');

is(subs::house_role_assign({
    is_server => 0, always_on => 0, mains_powered => 1, battery_only => 0,
}), 'member', 'a mains-powered but not always-on computer is a member');

is(subs::house_role_assign({ device => 'server' }), 'server',
    'the roster server device class maps to server');
is(subs::house_role_assign({ device => 'mobile' }), 'leaf',
    'the roster mobile device class maps to leaf');
is(subs::house_role_assign({
    device => 'computer', always_on => 1, power => { power_source => 'ac' },
}), 'hub', 'AC power facts make an always-on computer a hub');
is(subs::house_role_assign({
    device => 'laptop', power => { status => 'discharging' },
}), 'member', 'a discharging laptop remains a member');
is(subs::house_role_assign({
    device => 'phone', power => { status => 'charging' },
}), 'leaf', 'a charging phone remains a battery leaf');

# --- pure hub ranking, matching the jawnql-chunk policy order --------------

my @candidates = (
    { device_id => 'laptop', role => 'member', mains_powered => 1, disconnects_last_month => 2, reachable => 1 },
    { device_id => 'dev',    role => 'server', mains_powered => 1, disconnects_last_month => 9, reachable => 1 },
    { device_id => 'box',    role => 'hub',    mains_powered => 1, disconnects_last_month => 0, reachable => 1 },
    { device_id => 'phone',  role => 'leaf',   mains_powered => 0, disconnects_last_month => 0, reachable => 1 },
    { device_id => 'old-server', role => 'server', mains_powered => 1, disconnects_last_month => 0, reachable => 0 },
    { device_id => 'desktop', role => 'member', mains_powered => 1, disconnects_last_month => 5, reachable => 1 },
    { device_id => 'tablet', role => 'member', mains_powered => 0, disconnects_last_month => 1, reachable => 1 },
);

is_deeply(
    subs::hub_rank_candidates(\@candidates),
    [qw(dev box laptop desktop tablet)],
    'servers, hubs, mains members and battery members rank in decision-7 order'
);
is(subs::hub_select_candidate(\@candidates), 'dev',
    'the reachable server wins even with more disconnects');

my @without_server = grep { $_->{role} ne 'server' } @candidates;
is(subs::hub_select_candidate(\@without_server), 'box',
    'without a server, the least-disconnecting hub/mains machine wins');

my @all_down = map { +{ %{$_}, reachable => 0 } } @without_server;
is_deeply(subs::hub_rank_candidates(\@all_down), [],
    'unreachable candidates are omitted from the fallback list');
is(subs::hub_select_candidate(\@all_down), undef,
    'no reachable hub means local recording until one returns');

# --- roster adapter --------------------------------------------------------

my @rows = (
    { signatorial => 'dev',     device => 'server',   connection => 'active',   disconnects_last_month => 9 },
    { signatorial => 'box',     device => 'computer', always_on => 1, power_source => 'ac', connection => 'active', disconnects_last_month => 0 },
    { signatorial => 'laptop',  device => 'computer', power_source => 'ac', connection => 'active', disconnects_last_month => 2 },
    { signatorial => 'desktop', device => 'computer', power_source => 'ac', connection => 'active', disconnects_last_month => 5 },
    { signatorial => 'tablet',  device => 'mobile', role => 'member', connection => 'active', disconnects_last_month => 1 },
    { signatorial => 'old-server', device => 'server', connection => 'inactive', disconnects_last_month => 0 },
);

my $roster_candidates = subs::hub_candidates_from_roster({
    rows => \@rows, include_self => 0, now => $NOW,
});
is(ref $roster_candidates, 'ARRAY', 'the roster adapter returns candidates');
is_deeply(
    [ map { $_->{device_id} } @{$roster_candidates} ],
    [qw(dev box laptop desktop tablet old-server)],
    'every roster row becomes a candidate with its stable identity'
);
is_deeply(
    subs::hub_rank_candidates($roster_candidates),
    [qw(dev box laptop desktop tablet)],
    'roster facts produce the same ranked fallback order'
);

my $dynamic = subs::hub_select_dynamic({
    rows => \@rows, include_self => 0, now => $NOW,
});
is($dynamic->{device_id}, 'dev', 'dynamic roster selection returns the server');
is($dynamic->{role}, 'server', 'the selected server carries its assigned role');

my @roster_no_server = grep { ($_->{device} // '') ne 'server' } @rows;
my $dynamic_no_server = subs::hub_select_dynamic({
    rows => \@roster_no_server, include_self => 0, now => $NOW,
});
is($dynamic_no_server->{device_id}, 'box',
    'dynamic roster selection falls back to the least-disconnecting mains machine');

# Disconnect counts can be supplied by usage/roster code, or read from bounded
# event lists. Only disconnect-like events in the trailing month count.
my $event_row = {
    signatorial => 'flaky',
    device => 'computer',
    always_on => 1,
    power_source => 'ac',
    connection => 'active',
    disconnect_events => [
        { at => $NOW - 1_000, type => 'disconnect' },
        { at => $NOW - $MONTH - 1_000, type => 'disconnect' },
        { at => $NOW - 2_000, type => 'connect' },
        { at => $NOW - 3_000, event => 'peer offline' },
    ],
};
is(subs::hub_disconnect_count($event_row, { now => $NOW }), 2,
    'recent disconnect/offline events count; old and connect events do not');
is(subs::hub_disconnect_count({
    signatorial => 'flaky', disconnects_last_month => 7, disconnect_events => [ { at => $NOW } ],
}, { now => $NOW }), 7, 'an explicit monthly count wins over event parsing');
is(subs::hub_disconnect_count({ signatorial => 'mapped' }, {
    disconnects => { mapped => 4 },
}), 4, 'an injected usage map supplies the monthly count');

# Reachability uses the roster's current state and a short freshness window.
my $fresh_unknown = subs::hub_candidate_from_roster({
    signatorial => 'fresh', device => 'computer', connection => 'unknown',
    status => 'seen', server_time => $NOW - 60_000,
}, { now => $NOW });
is($fresh_unknown->{reachable}, 1, 'a recently seen roster row is reachable');
my $stale_unknown = subs::hub_candidate_from_roster({
    signatorial => 'stale', device => 'computer', connection => 'unknown',
    status => 'seen', server_time => $NOW - 20 * 60_000,
}, { now => $NOW });
is($stale_unknown->{reachable}, 0, 'a stale roster row is not reachable');
my $inactive_fresh = subs::hub_candidate_from_roster({
    signatorial => 'down', device => 'computer', connection => 'inactive',
    status => 'connected', server_time => $NOW - 1_000,
}, { now => $NOW });
is($inactive_fresh->{reachable}, 0, 'an explicit inactive connection wins over freshness');

# The local machine is a candidate by default, so a server does not need a
# remote_machines row to select itself. Tests inject the self facts to avoid
# host power probes.
my $self_hub = subs::hub_select_dynamic({
    rows => [],
    now => $NOW,
    self => {
        signatorial => 'selfsig',
        device => 'server',
        local_facts => 0,
    },
});
is($self_hub->{device_id}, 'selfsig', 'the local server can be the selected hub');
is($self_hub->{reachable}, 1, 'the local candidate is reachable');

done_testing();
