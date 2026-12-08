# tests-for: templates/apps/account.html.ep templates/apps/app_details.html.ep templates/apps/app_measure_details.html.ep templates/apps/app_measures.html.ep templates/apps/app_transaction.html.ep templates/apps/appointment_header.html.ep templates/apps/budget_current_information.html.ep templates/apps/chat.html.ep templates/apps/controller.html.ep templates/apps/email.html.ep templates/apps/evaluation.html.ep templates/apps/evaluation_report.html.ep templates/apps/intelligence/agents.html.ep templates/apps/intelligence/cost.html.ep templates/apps/intelligence/cost_plot.html.ep templates/apps/intelligence/evaluations.html.ep templates/apps/intelligence/history.html.ep templates/apps/intelligence/overview.html.ep templates/apps/intelligence/providers.html.ep templates/apps/inventory.html.ep templates/apps/network.html.ep templates/apps/network/controller.html.ep templates/apps/people/body.html.ep templates/apps/people_person.html.ep templates/apps/project.html.ep templates/apps/remote.html.ep templates/apps/tasks.html.ep templates/budget/runway.html.ep templates/budget/statement.html.ep templates/configure/qa_panel.html.ep templates/configure/restore_list.html.ep templates/configure/utility_controller.html.ep
# covers:    the data-reading markers on the records, money and system value
#            cells, so a learned Guide reading can find a displayed value by a
#            stable name.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $ROOT = repo_root();

my @templates = qw(
	templates/apps/account.html.ep
	templates/apps/app_details.html.ep
	templates/apps/app_measure_details.html.ep
	templates/apps/app_measures.html.ep
	templates/apps/app_transaction.html.ep
	templates/apps/appointment_header.html.ep
	templates/apps/budget_current_information.html.ep
	templates/apps/chat.html.ep
	templates/apps/controller.html.ep
	templates/apps/email.html.ep
	templates/apps/evaluation.html.ep
	templates/apps/evaluation_report.html.ep
	templates/apps/intelligence/agents.html.ep
	templates/apps/intelligence/cost.html.ep
	templates/apps/intelligence/cost_plot.html.ep
	templates/apps/intelligence/evaluations.html.ep
	templates/apps/intelligence/history.html.ep
	templates/apps/intelligence/overview.html.ep
	templates/apps/intelligence/providers.html.ep
	templates/apps/inventory.html.ep
	templates/apps/network.html.ep
	templates/apps/network/controller.html.ep
	templates/apps/people/body.html.ep
	templates/apps/people_person.html.ep
	templates/apps/project.html.ep
	templates/apps/remote.html.ep
	templates/apps/tasks.html.ep
	templates/budget/runway.html.ep
	templates/budget/statement.html.ep
	templates/configure/qa_panel.html.ep
	templates/configure/restore_list.html.ep
	templates/configure/utility_controller.html.ep
);

my %source;
foreach my $path (@templates) {
	$source{$path} = read_file("$ROOT/$path");
	like($source{$path}, qr/data-reading=/, "$path marks at least one reading");
}

# A representative marker from each area: the name is the template's stable
# key, never the translated label or the displayed number.
like($source{'templates/budget/runway.html.ep'},
	qr/data-reading="budget\.available"/, 'runway marks the money available');
like($source{'templates/budget/runway.html.ep'},
	qr/data-reading="budget\.runway"/, 'runway marks how long the money lasts');
like($source{'templates/apps/budget_current_information.html.ep'},
	qr/data-reading="budget\.value"/, 'the budget panel marks the current value');
like($source{'templates/apps/budget_current_information.html.ep'},
	qr/data-reading="budget\.status"/, 'and its status');
like($source{'templates/budget/statement.html.ep'},
	qr/data-reading="budget\.account\.<%= \$accounts->\{\$account\}->\{'app'\} %>\.balance"/,
	'each account marks its balance');
like($source{'templates/budget/statement.html.ep'},
	qr/data-reading="budget\.statement\.net_income"/, 'and the statement marks net income');
like($source{'templates/apps/evaluation_report.html.ep'},
	qr/data-reading="evaluation\.headline"/, 'the evaluation marks its headline');
like($source{'templates/apps/app_details.html.ep'},
	qr/data-reading="transaction\.<%= \$td %>"/, 'the transaction summary marks each total');
like($source{'templates/apps/tasks.html.ep'},
	qr/data-reading="tasks\.total\.<%= \$totes %>"/, 'the task admin marks each total');
like($source{'templates/apps/controller.html.ep'},
	qr/data-reading="controller\.volume\.master"/, 'the controller marks the master volume');
like($source{'templates/apps/intelligence/overview.html.ep'},
	qr/data-reading="intelligence\.tokens\.today"/, 'intelligence marks tokens today');
like($source{'templates/apps/inventory.html.ep'},
	qr/data-reading="inventory\.<%= \$card->\[3\] %>"/, 'an inventory card marks its all-time figure');

done_testing();
