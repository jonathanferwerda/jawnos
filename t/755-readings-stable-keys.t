# tests-for: templates/apps/transaction/models.html.ep templates/apps/transaction/options.html.ep templates/apps/transaction/expense.html.ep templates/apps/transaction/income.html.ep templates/appointment_details.html.ep templates/apps/phone.html.ep templates/apps/evaluation_controls.html.ep templates/apps/evaluation_wide_controls.html.ep lib/JawnOS/Controller/manager_transaction.pm
# covers:    Repeated rows carry a stable key instead of relying on the page-agent
#            ordinal: the model and option rows include the appointment row, the
#            phone lines include their pane and line, and the narrow/wide
#            evaluation controls are told apart.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);
use Mojo::Template;

my $root = repo_root();
my %src;
$src{$_} = read_file("$root/templates/$_") for qw(
	apps/transaction/models.html.ep
	apps/transaction/options.html.ep
	apps/transaction/expense.html.ep
	apps/transaction/income.html.ep
	appointment_details.html.ep
	apps/phone.html.ep
	apps/evaluation_controls.html.ep
	apps/evaluation_wide_controls.html.ep
);

like($src{'apps/transaction/models.html.ep'},
	qr/my \$reading_row = &subs::html_name\(\$c->stash\('row_key'\) \|\| \$l->\{'timestamp'\} \|\| \$l->\{'uuid'\} \|\| 'main'\)/,
	'a model row is keyed by its appointment row');
like($src{'apps/transaction/expense.html.ep'},
	qr/row_key => \(\$app->\{'timestamp'\} \|\| \$app->\{'uuid'\} \|\| \$appts->\{\$a\}->\{'timestamp'\}\)/,
	'the new transaction form keys on its own timestamp, which the saved row keeps');
like($src{'apps/transaction/income.html.ep'},
	qr/row_key => \(\$app->\{'timestamp'\}/,
	'and income does the same');
# The autofill route re-renders both partials outside the form. It passes the
# key, but the partials read it from the stash so a caller that forgets cannot
# turn an optional value into an undeclared lexical and a 500.
my $autofill = read_file("$root/lib/JawnOS/Controller/manager_transaction.pm");
like($autofill, qr/row_key => \$row_key/,
	'the autofill route hands the model/option partials a row key');
like($autofill, qr/my \$row_key = \(\$l->\{'timestamp'\} \|\| \$l->\{'uuid'\} \|\| 'main'\)/,
	'keyed on the same appointment row the partials render');
like($src{'appointment_details.html.ep'},
	qr/row_key => \(\$l->\{'timestamp'\} \|\| \$l->\{'uuid'\}\)/,
	'a saved detail row uses its timestamp before its uuid');
like($src{'apps/transaction/models.html.ep'},
	qr/data-reading="transaction\.model\.<%= \$reading_row %>\.packaging"/,
	'the model packaging carries the row key');
like($src{'apps/transaction/models.html.ep'},
	qr/data-reading="transaction\.model\.<%= \$reading_row %>\.quantity"/,
	'and the model quantity');
like($src{'apps/transaction/options.html.ep'},
	qr/data-reading="transaction\.option\.<%= \$reading_row %>\.<%= lc &subs::html_name\(\$os->\{'uuid'\} \|\| \$os->\{'name'\}\) %>\.quantity"/,
	'an option row is keyed by its appointment row and option id');
like($src{'apps/phone.html.ep'},
	qr/phone\.contact\.known\.<%= \$contact->\{'app'\} %>\.line\.<%= \$line_i %>/,
	'a known contact line names its pane and line');
like($src{'apps/phone.html.ep'},
	qr/phone\.contact\.all\.<%= \$contact->\{'app'\} %>\.line\.<%= \$line_i %>/,
	'and the all pane cannot collide with it');
like($src{'apps/evaluation_controls.html.ep'},
	qr/data-reading="evaluation\.controls\.last_run"/,
	'the narrow evaluation control names its variant');
like($src{'apps/evaluation_wide_controls.html.ep'},
	qr/data-reading="evaluation\.wide\.last_run"/,
	'and the wide one names the other');

# The key is optional: with no row_key in the stash the partials must fall back
# to the row (or 'main'), not die with an undeclared $row_key.
{
	package FakeRowC;
	sub new { return bless { stash => {} }, shift }
	sub stash { my ($self, $key) = @_; return $self->{stash}{$key} }
	package subs;
	sub html_name { my $v = shift // ''; $v =~ s/[^A-Za-z0-9]+/-/g; return $v }
	sub format_name { return $_[0] // '' }
	sub models_by_name { return @_ }
	sub icon_path { return '/icons/view.png' }
	package Manager;
	sub measures_all { return {} }
	package gb;
	our $measures = {};
	package main;

	my $mt = Mojo::Template->new(
		vars => 1, auto_escape => 1,
		prepend => 'my $self = my $c = FakeRowC->new;'
	);
	my $models = eval {
		$mt->render($src{'apps/transaction/models.html.ep'}, {
			settings => {},
			models => [ { name => 'main', uuid => 'm1' } ],
			l => { app => 'cigarette' },
			source => 'transaction',
		});
	};
	ok(!$@, 'models render without row_key in the stash') or diag $@;
	like($models // '', qr/appointment_model_selector/, 'and still draw the chooser');

	my $options = eval {
		$mt->render($src{'apps/transaction/options.html.ep'}, {
			options => [ { name => 'tea', uuid => 'o1', option_category => 'cat1' } ],
			option_categories => [ { uuid => 'cat1', name => 'Drinks' } ],
			l => { app => 'dinner' },
			source => 'transaction',
		});
	};
	ok(!$@, 'options render without row_key in the stash') or diag $@;
	like($options // '', qr/appointment_option/, 'and still draw the options');
}

done_testing();
