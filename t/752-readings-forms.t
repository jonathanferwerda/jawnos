# tests-for: templates/apps/app_file.html.ep templates/apps/clothesline/settings.html.ep templates/apps/edit_app.html.ep templates/apps/evaluation_controls.html.ep templates/apps/evaluation_wide_controls.html.ep templates/apps/ide_files.html.ep templates/apps/music/configuration.html.ep templates/apps/transaction/expense.html.ep templates/apps/transaction/income.html.ep templates/apps/transaction/inventory.html.ep templates/apps/transaction/models.html.ep templates/apps/transaction/options.html.ep templates/apps/transaction/refund.html.ep templates/apps/transaction/transfer.html.ep
# covers:    the data-reading markers on the form and editor values, so a learned
#            Guide reading can find a transaction field, a model/option row, a
#            file value, an evaluation setting, a clothesline state or a music
#            setting by a stable name rather than the translated label.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $ROOT = repo_root();

my @templates = qw(
	templates/apps/app_file.html.ep
	templates/apps/clothesline/settings.html.ep
	templates/apps/edit_app.html.ep
	templates/apps/evaluation_controls.html.ep
	templates/apps/evaluation_wide_controls.html.ep
	templates/apps/ide_files.html.ep
	templates/apps/music/configuration.html.ep
	templates/apps/transaction/expense.html.ep
	templates/apps/transaction/income.html.ep
	templates/apps/transaction/inventory.html.ep
	templates/apps/transaction/models.html.ep
	templates/apps/transaction/options.html.ep
	templates/apps/transaction/refund.html.ep
	templates/apps/transaction/transfer.html.ep
);

my %source;
foreach my $path (@templates) {
	$source{$path} = read_file("$ROOT/$path");
	like($source{$path}, qr/data-reading=/, "$path marks at least one reading");
}

# A representative marker from each area: the name is the template's stable
# key, never the translated label or the displayed number.
like($source{'templates/apps/transaction/expense.html.ep'},
	qr/data-reading="transaction\.expense\.amount"/, 'an expense line marks its amount');
like($source{'templates/apps/transaction/expense.html.ep'},
	qr/data-reading="transaction\.expense\.vendor"/, 'and its vendor');
like($source{'templates/apps/transaction/inventory.html.ep'},
	qr/data-reading="transaction\.inventory\.amount"/, 'an inventory move marks its amount');
like($source{'templates/apps/transaction/models.html.ep'},
	qr/data-reading="transaction\.model\.<%= \$reading_row %>\.packaging"/, 'a model row marks its packaging');
like($source{'templates/apps/transaction/options.html.ep'},
	qr/data-reading="transaction\.option\.<%= \$reading_row %>\.<%= lc &subs::html_name\(\$os->\{'uuid'\} \|\| \$os->\{'name'\}\) %>\.quantity"/,
	'an option row names its own quantity');
like($source{'templates/apps/transaction/refund.html.ep'},
	qr/data-reading="transaction\.refund\.category"/, 'a refund marks its category');
like($source{'templates/apps/transaction/transfer.html.ep'},
	qr/data-reading="transaction\.transfer\.to"/, 'a transfer marks its destination');
like($source{'templates/apps/app_file.html.ep'},
	qr/data-reading="file\.<%= lc\(\$f->\{'uuid'\}\) %>\.function"/,
	'a file marks its image function');
like($source{'templates/apps/edit_app.html.ep'},
	qr/data-reading="editor\.timestamp"/, 'the editor marks its timestamp');
like($source{'templates/apps/evaluation_controls.html.ep'},
	qr/data-reading="evaluation\.depth\.value"/, 'the evaluation marks its depth');
like($source{'templates/apps/clothesline/settings.html.ep'},
	qr/data-reading="clothesline\.anticipatory\.on"/, "the clothesline marks the head's on state");
like($source{'templates/apps/music/configuration.html.ep'},
	qr/data-reading="music\.configuration\.library"/, 'music configuration marks its library');

done_testing();
