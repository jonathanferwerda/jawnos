# tests-for: public/css/universal.css public/css/manager.css public/css/music.css public/css/chat.css templates/apps/video/style.html.ep templates/apps/inventory.html.ep templates/mail/email_configure.html.ep
# covers:    The *_thumb size classes are one fixed scale: every tier sets an
#            explicit width and height, box-sizing and object-fit, and the
#            border, plate and corner come from the theme tokens, so a picture
#            cannot draw tiny or huge from its own aspect ratio. App overrides
#            set a matching width, text buttons no longer wear a thumb class,
#            and a chat photo keeps the 180x140 preview box.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $univ = read_file("$root/public/css/universal.css");

my %size = (
	miniscule_thumb => 20,
	tiny_thumb      => 32,
	petite_thumb    => 36,
	little_thumb    => 40,
	medium_thumb    => 50,
	large_thumb     => 80,
	huge_thumb      => 120,
	massive_thumb   => 160,
	gigantic_thumb  => 200,
);
my $names = join '|', sort keys %size;

# The shared base carries the framing every tier shares.
my ($base) = $univ =~ /((?:\.miniscule_thumb, \.tiny_thumb[^{]*)\{[^}]*\})/s;
ok(defined $base, 'the size classes share one base rule');
like($base // '', qr/box-sizing:\s*border-box/, 'the box includes its border');
like($base // '', qr/object-fit:\s*cover/, 'a picture is framed, not stretched');
like($base // '', qr/object-position:\s*center/, 'and centred');
like($base // '', qr/border-color:\s*var\(--button_border_colour, var\(--line\)\)/,
	'the border uses the themed control colour, not currentColor');
like($base // '', qr/background-color:\s*var\(--panel-2/, 'the plate uses the theme surface');
like($base // '', qr/border-width:\s*var\(--button_border/, 'the border width follows the Button Border setting');

for my $name (sort keys %size) {
	my $px = $size{$name};
	my ($rule) = $univ =~ /^\.\Q$name\E\s*\{([^}]*)\}/m;
	ok(defined $rule, "$name has its own size rule");
	like($rule // '', qr/(?<!-)width:\s*${px}px\b/, "$name is $px wide");
	like($rule // '', qr/(?<!-)height:\s*${px}px\b/, "and $px tall");
	like($rule // '', qr/border-radius:\s*(?:calc\(var\(--jawnos-corner, 12px\)|var\(--jawnos-corner, 12px\))/,
		"${name} corner follows the theme corner radius");
}

unlike($univ, qr/\.(?:$names)\s*\{[^}]*border:\s*solid\s*;/s,
	'no size class uses a color-less border shorthand');
unlike($univ, qr/\.(?:$names)\s*\{[^}]*max-width:\s*\d+px/s,
	'no size class caps only a max width instead of a fixed width');

# Overrides that size a specific spot set both axes too.
my $manager = read_file("$root/public/css/manager.css");
like($manager, qr/img\.medium_thumb \{ width: 40px; height: 40px; \}/, 'the security table medium icon is a 40px box');
like($manager, qr/img\.little_thumb \{ width: 28px; height: 28px; \}/, 'its little icon is 28px');
like($manager, qr/img\.large_thumb \{ width: 56px; height: 56px; \}/, 'and its large icon is 56px');

my $music = read_file("$root/public/css/music.css");
like($music, qr/#music #audio_controls img\.medium_thumb \{\s*width: 44px;\s*height: 44px;/s,
	'the music transport icon is a 44px box');
like($music, qr/#music #audio_controls img\.medium_thumb \{ width: 32px; height: 32px; \}/,
	'and 32px on a phone');

my $video_style = read_file("$root/templates/apps/video/style.html.ep");
like($video_style, qr/\.music_player_bar \.medium_thumb \{ width: 42px; height: 42px;/,
	'the player bar transport is a 42px box');
like($video_style, qr/\.music_player_bar \.medium_thumb \{ width: 36px; height: 36px; \}/,
	'and compacts to 36px in a narrow player');
like($video_style, qr/\.music_player_bar \.little_thumb \{ width: 34px; height: 34px;/,
	'the player bar little icon is 34px');
like($video_style, qr/\.music_player_bar \.little_thumb \{ width: 30px; height: 30px; \}/,
	'and 30px in a narrow player');

# A text button keeps its own button rule rather than wearing a thumb class.
my $inventory = read_file("$root/templates/apps/inventory.html.ep");
unlike($inventory, qr/<button[^>]*class="[^"]*\b(?:$names)\b/, 'the inventory page button is not a thumb');
like($inventory, qr/class="statistic_page hover"/, 'it keeps its statistic_page class');
my $email_config = read_file("$root/templates/mail/email_configure.html.ep");
unlike($email_config, qr/<button[^>]*class="[^"]*\b(?:$names)\b/, 'the Add Server button is not a thumb');
like($email_config, qr/class="email_config_server_add hover"/, 'it keeps its email_config_server_add class');

# A chat photo keeps the 180x140 preview box instead of the 40px icon box.
my $chat = read_file("$root/public/css/chat.css");
like($chat, qr/\.chat_shell \.chat_messages \.mail_message_attachments img\.chat_photo \{\s*width: auto;\s*height: auto;/s,
	'a chat photo releases the fixed thumb box');
like($chat, qr/\.chat_shell \.chat_messages \.mail_message_attachments img \{\s*max-width: 180px;\s*max-height: 140px;/s,
	'and stays inside the 180x140 preview box');

done_testing();
