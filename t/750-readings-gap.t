# tests-for: templates/apps/coding_chat.html.ep templates/apps/games.html.ep templates/apps/games/player.html.ep templates/apps/information.html.ep templates/apps/intelligence/rules.html.ep templates/apps/inventory_info.html.ep templates/apps/music/remote.html.ep templates/apps/music/track_description.html.ep templates/apps/music/track_rows.html.ep templates/apps/notifications.html.ep templates/apps/packages.html.ep templates/apps/phone.html.ep templates/apps/search.html.ep templates/apps/sound/media.html.ep templates/apps/stage.html.ep templates/apps/transaction/transfer.html.ep
# covers:    The remaining value surfaces name the element that displays their
#            reading with data-reading, so a learned Guide read can find a
#            notification list, a package status, a phone call's time, an
#            intelligence rule, a gallery track's tags or a game card by a
#            stable name rather than a translated label or the number it shows.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $ROOT = repo_root();

my @templates = qw(
	templates/apps/coding_chat.html.ep
	templates/apps/games.html.ep
	templates/apps/games/player.html.ep
	templates/apps/information.html.ep
	templates/apps/intelligence/rules.html.ep
	templates/apps/inventory_info.html.ep
	templates/apps/music/remote.html.ep
	templates/apps/music/track_description.html.ep
	templates/apps/music/track_rows.html.ep
	templates/apps/notifications.html.ep
	templates/apps/packages.html.ep
	templates/apps/phone.html.ep
	templates/apps/search.html.ep
	templates/apps/sound/media.html.ep
	templates/apps/stage.html.ep
	templates/apps/transaction/transfer.html.ep
);

my %source;
foreach my $path (@templates) {
	$source{$path} = read_file("$ROOT/$path");
	like($source{$path}, qr/data-reading=/, "$path marks at least one reading");
}

# --- the panels and their status lines ------------------------------------
like($source{'templates/apps/inventory_info.html.ep'},
	qr/data-reading="statistics\.period\.summary"/,
	'the statistics popup marks its period summary');
like($source{'templates/apps/notifications.html.ep'},
	qr/data-reading="notifications\.appointments"/,
	'notifications marks the appointment list');
like($source{'templates/apps/stage.html.ep'},
	qr/data-reading="stage\.note"/, 'the stage marks its run note');
like($source{'templates/apps/search.html.ep'},
	qr/data-reading="search\.safesearch"/, 'search marks its SafeSearch state');

# --- music and media -------------------------------------------------------
like($source{'templates/apps/music/track_rows.html.ep'},
	qr/data-reading="music\.track\.<%= \$n %>\.title"/,
	'a track card keys its title by the row number');
like($source{'templates/apps/music/track_rows.html.ep'},
	qr/data-reading="music\.track\.<%= \$n %>\.duration"/,
	'and its duration');
like($source{'templates/apps/music/track_description.html.ep'},
	qr/data-reading="music\.track\.<%= \$f->\{'file_uuid'\} %>\.<%= \$t %>"/,
	'the detail panel keys each tag by the file and the tag');
like($source{'templates/apps/music/remote.html.ep'},
	qr/data-reading="music\.remote\.sound\.status"/,
	'the remote Music panel marks its sound status');
like($source{'templates/apps/sound/media.html.ep'},
	qr/data-reading="sound\.media\.devices"/,
	'the browser media list is a sound reading');

# --- phone ----------------------------------------------------------------
like($source{'templates/apps/phone.html.ep'},
	qr/data-reading="phone\.status"/, 'the phone marks its call status');
like($source{'templates/apps/phone.html.ep'},
	qr/data-reading="phone\.call\.<%= \$call->\{'uuid'\} %>\.time"/,
	'a logged call keys its time by the call uuid');
like($source{'templates/apps/phone.html.ep'},
	qr/data-reading="phone\.gateway\.<%= \$g->\{'rank'\} %>\.status"/,
	'a gateway keys its status by its rank');

# --- system, records and agents -------------------------------------------
like($source{'templates/apps/packages.html.ep'},
	qr/data-reading="packages\.status"/, 'packages marks its status line');
like($source{'templates/apps/information.html.ep'},
	qr/data-reading="information\.option\.<%= \$oc %>\.<%= \$col %>"/,
	'an option row keys its figure by category and column');
like($source{'templates/apps/transaction/transfer.html.ep'},
	qr/data-reading="transaction\.transfer\.from"/,
	'the transfer marks the source account');
like($source{'templates/apps/coding_chat.html.ep'},
	qr/data-reading="coding\.fixes\.count"/, 'the coding agent marks its fixes count');
like($source{'templates/apps/intelligence/rules.html.ep'},
	qr/data-reading="intelligence\.command\.<%= \$i %>\.name"/,
	'a command keys its name by its index');
like($source{'templates/apps/games.html.ep'},
	qr/data-reading="games\.game\.<%= \$game->\{'id'\} %>\.title"/,
	'a game card keys its title by the game id');
like($source{'templates/apps/games/player.html.ep'},
	qr/data-reading="games\.player\.status"/, 'the DOS player marks its status note');

# --- every literal name follows the scheme --------------------------------
my @named;
for my $file ( sort keys %source ) {
	while ( $source{$file} =~ /data-reading="([^"]*)"/g ) {
		my $name = $1;
		next if $name =~ /<%/;    # a name composed from the template's own key
		push @named, [ $file, $name ];
	}
}
ok( scalar @named >= 12, 'the remaining value surfaces carry a dozen or more static reading names' );
for my $pair ( @named ) {
	my ( $file, $name ) = @$pair;
	like( $name, qr/\A[a-z0-9][a-z0-9_.-]*\z/,
		"$file names a reading '$name' in the lowercase scheme" );
}

done_testing();
