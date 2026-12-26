# tests-for: lib/JawnOS/Domain/UiMailbox.pm lib/JawnOS/Domain/UiPeopleRels.pm lib/JawnOS/Domain/UiPeopleDupes.pm lib/JawnOS/Domain/UiApptStats.pm lib/JawnOS/Domain/UiVideo.pm lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm
# covers:    A10.2 second five remaining list/detail ports: mailbox messages,
#            people relationships, people duplicates, appointment stats and
#            video sources.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Cwd qw(abs_path);
use Test::More;
use JawnOSTest;

my @screens = (
  {
    app => 'mailbox', title => 'Mailbox', list => 'messages', row => 'msg_0',
    refresh => 'mailbox.refresh',
    state => { messages => [ { timestamp => 1, line => 'Ada - hello there' } ], scroll => 0 },
    count => '1 message', rowtext => qr/Ada - hello there/,
    empty_state => { messages => [] }, empty => qr/No messages/,
  },
  {
    app => 'people_rels', title => 'People relationships', list => 'chips', row => 'chip_0',
    refresh => 'people_rels.refresh',
    state => { chips => [ { line => 'Family: Ada' } ], scroll => 0 },
    count => '1 relationship', rowtext => qr/Family: Ada/,
    empty_state => { chips => [] }, empty => qr/No relationship chips/,
  },
  {
    app => 'people_dupes', title => 'People duplicates', list => 'dupes', row => 'dupe_0',
    refresh => 'people_dupes.refresh',
    state => { dupes => [ { line => 'Ada - 2 duplicates (ada, ada2)' } ], scroll => 0 },
    count => '1 group', rowtext => qr/Ada - 2 duplicates/,
    empty_state => { dupes => [] }, empty => qr/No duplicate people/,
  },
  {
    app => 'appt_stats', title => 'Appointment stats', list => 'periods', row => 'period_0',
    refresh => 'appt_stats.refresh',
    state => { periods => [ { line => 'Today: 3 appointments (1h 20m)' } ], scroll => 0 },
    count => '1 period', rowtext => qr/Today: 3 appointments/,
    empty_state => { periods => [] }, empty => qr/No appointment statistics/,
  },
  {
    app => 'video_sources', title => 'Video sources', list => 'cameras', row => 'cam_0',
    refresh => 'video_sources.refresh',
    state => { running => 1, cameras => [ { line => 'HD Webcam' } ], scroll => 0 },
    count => '1 camera', rowtext => qr/HD Webcam/,
    empty_state => { running => 0, cameras => [] }, empty => qr/Video engine not running/,
  },
);

for my $s (@screens) {
  ok(subs::ui_protocol_known($s->{app}), "$s->{app} is a known protocol screen");
  ok(!subs::ui_protocol_local($s->{app}), "$s->{app} reads live Manager state");

  my $ui = subs::ui_protocol_state($s->{app}, 480, 320, $s->{state}, 1);
  my %it = map { ($_->{id} // '') => $_ } @{ $ui->{items} || [] };
  is($it{title}{text}, $s->{title}, "$s->{app} title");
  is($it{count}{text}, $s->{count}, "$s->{app} count line");
  is($it{ $s->{list} }{role}, 'list', "$s->{app} has a scrollable list");
  like($it{ $s->{row} }{text}, $s->{rowtext}, "$s->{app} first row");
  is($it{refresh}{action}, $s->{refresh}, "$s->{app} refresh action");

  my $empty = subs::ui_protocol_state($s->{app}, 480, 320, $s->{empty_state}, 2);
  my %e = map { ($_->{id} // '') => $_ } @{ $empty->{items} || [] };
  like($e{empty}{text}, $s->{empty}, "$s->{app} empty placeholder");

  my $press = subs::ui_protocol_action($s->{app},
    { type => 'action', kind => 'press', target => 'refresh', value => $s->{refresh} });
  ok($press->{handled} && $press->{force}, "$s->{app} refresh asks for fresh state");

  my $scroll = subs::ui_protocol_action($s->{app},
    { type => 'action', kind => 'scroll', target => $s->{list}, value => '24' });
  ok($scroll->{handled}, "$s->{app} wheel scroll is handled");
}

{
  no warnings 'once';

  local *Manager::email_folder_rows = sub { return [ {} ]; };
  local *Manager::email_threads = sub {
    return [ { last => { timestamp => 1, email => 'a@b' }, rows => [ {} ] } ];
  };
  local *Manager::email_thread_annotate = sub {
    my ($threads, $suds) = @_;
    for my $t (@{ ref $threads eq 'ARRAY' ? $threads : [] }) {
      $t->{subject} = 'Live subject';
      $t->{snippet} = 'live snippet';
      $t->{party} = 'a@b';
    }
    return $threads;
  };
  my $m = subs::ui_protocol_state('mailbox', 480, 320, undef, 20);
  my %mi = map { ($_->{id} // '') => $_ } @{ $m->{items} || [] };
  like($mi{msg_0}{text}, qr/Live subject/, 'mailbox source reads the email thread pipeline');

  local *subs::people_index = sub { return { apps => { ada => {} }, uuid_app => {} }; };
  local *subs::people_chips = sub {
    return [ { label => 'Family', name => 'Ada', construct => 'family' } ];
  };
  my $r = subs::ui_protocol_state('people_rels', 480, 320, undef, 21);
  my %ri = map { ($_->{id} // '') => $_ } @{ $r->{items} || [] };
  like($ri{chip_0}{text}, qr/Family: Ada/, 'relationships source flat-maps people_chips');

  local *subs::people_list = sub {
    return [ { name => 'Ada', uuid => 'u1', status => 'active' },
             { name => 'Ada', uuid => 'u2', status => 'active' } ];
  };
  local *subs::people_duplicate_groups = sub {
    return { name_groups => [ { name => 'Ada', count => 2, uuids => [ 'u1', 'u2' ], apps => [ 'ada', 'ada2' ] } ],
             app_groups => [] };
  };
  my $d = subs::ui_protocol_state('people_dupes', 480, 320, undef, 22);
  my %di = map { ($_->{id} // '') => $_ } @{ $d->{items} || [] };
  like($di{dupe_0}{text}, qr/Ada - 2 duplicates/, 'duplicates source reads people_list + groups');

  local *subs::appointment_rollup = sub {
    return { activity => { coffee => { count => 5, duration => 1 } } };
  };
  local *subs::appointment_statistics_for = sub {
    return { periods => [ { key => 'today', label => 'Today', count => 3, duration => 80 * 60000 } ] };
  };
  my $a = subs::ui_protocol_state('appt_stats', 480, 320, undef, 23);
  my %ai = map { ($_->{id} // '') => $_ } @{ $a->{items} || [] };
  like($ai{period_0}{text}, qr/Today: 3 appointments/, 'stats source reads rollup + statistics_for');
}

done_testing();  # A10.2 second five-screen batch (mailbox/rels/dupes/stats/video)
