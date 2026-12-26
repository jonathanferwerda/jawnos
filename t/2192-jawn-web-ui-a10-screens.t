# tests-for: lib/JawnOS/Domain/UiEvalHeadlines.pm lib/JawnOS/Domain/UiEvalReports.pm lib/JawnOS/Domain/UiHandbookJournal.pm lib/JawnOS/Domain/UiApptRollup.pm lib/JawnOS/Domain/UiApptNames.pm lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm
# covers:    the A10.2 next five remaining Manager pages ported to native protocol
#            screens: evaluation headlines, evaluation reports, handbook journal,
#            appointment activity rollup and tracked appointment/app names.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Cwd qw(abs_path);
use Test::More;
use JawnOSTest;

my @screens = (
  {
    app => 'eval_headlines', title => 'Evaluation headlines', list => 'headlines',
    row => 'headline_0', refresh => 'eval_headlines.refresh',
    state => { headlines => [ { timestamp => 1700000000000, headline => 'House rested well' } ], scroll => 0 },
    count => '1 headline', rowtext => qr/House rested well/,
    empty_state => { headlines => [] }, empty => qr/No evaluation headlines/,
  },
  {
    app => 'eval_reports', title => 'Evaluation reports', list => 'reports',
    row => 'report_0', refresh => 'eval_reports.refresh',
    state => { reports => [ { timestamp => 1, uuid => 'u1', headline => 'Weekly evaluation report' } ], scroll => 0 },
    count => '1 report', rowtext => qr/Weekly evaluation report/,
    empty_state => { reports => [] }, empty => qr/No evaluation reports/,
  },
  {
    app => 'handbook_journal', title => 'Handbook journal', list => 'entries',
    row => 'entry_0', refresh => 'handbook_journal.refresh',
    state => { entries => [ { timestamp => 1, source => 'notes', text => 'Bought milk and eggs' } ], scroll => 0 },
    count => '1 entry', rowtext => qr/Bought milk and eggs/,
    empty_state => { entries => [] }, empty => qr/No journal entries/,
  },
  {
    app => 'appt_rollup', title => 'Appointment activity', list => 'rollup',
    row => 'rollup_0', refresh => 'appt_rollup.refresh',
    state => { apps => [ { app => 'coffee', count => 12, duration => 200 * 60000 } ], scroll => 0 },
    count => '1 app', rowtext => qr/coffee - 12 appointments \(3h 20m\)/,
    empty_state => { apps => [] }, empty => qr/No appointment activity/,
  },
  {
    app => 'appt_names', title => 'Tracked apps', list => 'apps',
    row => 'app_0', refresh => 'appt_names.refresh',
    state => { names => [ 'coffee', 'sleep' ], scroll => 0 },
    count => '2 apps', rowtext => qr/^coffee$/,
    empty_state => { names => [] }, empty => qr/No tracked appointments/,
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
  local *subs::evaluation_headline_list = sub { return [ { timestamp => 1, headline => 'Live headline' } ]; };
  local *subs::evaluation_history_reports = sub { return [ { timestamp => 1, headline => 'Live report' } ]; };
  local *subs::appointment_rollup = sub { return { activity => { coffee => { count => 3, duration => 60000 } } }; };
  local *subs::appointment_names = sub { return { coffee => 1, sleep => 1 }; };
  local *Manager::handbook_journal_entries = sub {
    return [ { timestamp => 1, source => 'notes', snippet => 'Live entry', text => 'Live entry' } ];
  };

  my $h = subs::ui_protocol_state('eval_headlines', 480, 320, undef, 10);
  my %hi = map { ($_->{id} // '') => $_ } @{ $h->{items} || [] };
  like($hi{headline_0}{text}, qr/Live headline/, 'headlines source reads evaluation_headline_list');

  my $r = subs::ui_protocol_state('eval_reports', 480, 320, undef, 11);
  my %ri = map { ($_->{id} // '') => $_ } @{ $r->{items} || [] };
  like($ri{report_0}{text}, qr/Live report/, 'reports source reads evaluation_history_reports');

  my $j = subs::ui_protocol_state('handbook_journal', 480, 320, undef, 12);
  my %ji = map { ($_->{id} // '') => $_ } @{ $j->{items} || [] };
  like($ji{entry_0}{text}, qr/Live entry/, 'journal source reads Manager::handbook_journal_entries');

  my $a = subs::ui_protocol_state('appt_rollup', 480, 320, undef, 13);
  my %ai = map { ($_->{id} // '') => $_ } @{ $a->{items} || [] };
  like($ai{rollup_0}{text}, qr/coffee - 3 appointments/, 'rollup source reads appointment_rollup');

  my $n = subs::ui_protocol_state('appt_names', 480, 320, undef, 14);
  my %ni = map { ($_->{id} // '') => $_ } @{ $n->{items} || [] };
  is($ni{app_0}{text}, 'coffee', 'names source reads appointment_names (sorted)');
}

done_testing();
