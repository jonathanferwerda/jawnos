# tests-for: lib/JawnOS/Routes/manager_misc9.pm lib/JawnOS/Controller/manager_misc9.pm public/js/manager/studio/20_media.js public/js/manager/studio/06_controls.js templates/studio/markup.html.ep templates/studio/style.html.ep perl/help/topics_apps.pl t/525-studio-media-import.t
# covers:    The Media sheet's Import: a route that copies an appointment file
#            or a Folders path into the recording folder as audio or video; the
#            Save that adopts the copy into the song's file list (imports_json)
#            and gives the take a portable /file_open URL; the client pick mode
#            that arms the sheet, captures the three card shapes in the capture
#            phase, leaves the sheet open while armed and cancels on Escape.

use strict;
use warnings;

use FindBin;
use Test::More;

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $root       = $FindBin::Bin;
$root =~ s{/t$}{};
my $routes     = slurp("$root/lib/JawnOS/Routes/manager_misc9.pm");
my $controller = slurp("$root/lib/JawnOS/Controller/manager_misc9.pm");
my $media      = slurp("$root/public/js/manager/studio/20_media.js");
my $controls   = slurp("$root/public/js/manager/studio/06_controls.js");
my $markup     = slurp("$root/templates/studio/markup.html.ep");
my $style      = slurp("$root/templates/studio/style.html.ep");
my $help       = slurp("$root/perl/help/topics_apps.pl");

# --- the route and its action -------------------------------------------------
like($routes, qr/\[44046, 'post', '\/manager\/studio\/import', 'action_44046'\]/,
	'the studio import route is registered on index 44046');
like($controller, qr/^sub action_44046\b/m,
	'the import action exists in the controller');
like($controller, qr/# POST \/manager\/studio\/import/,
	'the action says which route it answers');

# --- resolving a source -------------------------------------------------------
like($controller, qr/&attachment_resolve\(\{ uuid => \$file_uuid \}\)/,
	'an appointment file is resolved by its uuid');
unlike($controller, qr/&attachment_resolve\(\{ uuid => \$file_uuid, f =>/,
	'a request path is not used as an appointment file hint');
like($controller, qr/&attachment_plain_path\(/,
	'a sealed appointment file is decrypted to a plain copy');
like($controller, qr/\$source =~ \/\\\.enc\\z\/i/,
	'only a sealed source is decrypted');
like($controller, qr/&subs::path_is_under\(\$abs, &subs::home\('~'\), '\/sdcard', '\/storage'\)/,
	'a Folders path must sit under a house root');
like($controller, qr/Cwd::abs_path\(\$path\)/,
	'a Folders path is resolved to its real location');
like($controller, qr/-f \$abs && -r \$abs/,
	'a Folders source must be a readable regular file');
like($controller, qr/that file is not on this machine/,
	'a source with no local file is refused');

# --- audio and video only -----------------------------------------------------
like($controller, qr/my \$mime = \(\$ext && \$media_type_for_ext\{\$ext\}\) \? \$media_type_for_ext\{\$ext\} : ''/,
	'the extension is read through the media type map');
like($controller, qr/\$mime =~ m\{\\A\(\?:audio\|video\)\/\}/,
	'only audio and video are accepted');
like($controller, qr/only an audio or video file can be imported/,
	'a picture or document is refused with a clear error');
like($controller, qr/my \$kind = \$mime =~ m\{\\Avideo\/\} \? 'video' : 'audio'/,
	'the accepted file is named audio or video');

# --- the copy -----------------------------------------------------------------
like($controller, qr/my \$drawer = File::Spec->catdir\(\$folder, 'studio'\)/,
	'the copy goes into the recording folder\'s studio drawer');
like($controller, qr/sub studio_media_import_copy\b/,
	'one helper reserves and writes the copy');
like($controller, qr/sysopen\(my \$fh, \$path, O_WRONLY \| O_CREAT \| O_EXCL, 0666\)/,
	'O_EXCL reserves the imported name');
like($controller, qr/"studio-import-\$epoch-\$n\.\$ext"/,
	'the copy is named studio-import-<epoch>-<n>.<ext>');
like($controller, qr/if \(\$!\{EEXIST\}\) \{ \$n\+\+; next; \}/,
	'a taken name moves to the next n');
like($controller, qr/return \(\"the imported file could not be copied: \$why\", undef\)/,
	'a failed copy removes its reservation and reports');
like($controller, qr/unlink \$temp if -f \$temp|unlink \$temp;/,
	'the decrypted scratch copy is removed');
like($controller, qr/if \(defined \$temp && defined \$sealed && \$temp ne \$sealed && -f \$temp\)/,
	'only a decrypted temp different from the source is unlinked');

# --- the answer ---------------------------------------------------------------
like($controller, qr/src      => '\/file_open\?file=' \. uri_encode\(\$target\)/,
	'the copy is answered with a /file_open URL');
like($controller, qr/name     => \$name/,
	'the original basename is answered');
like($controller, qr/encoding => \$mime/,
	'the answer carries the mime type');
like($controller, qr/duration => \$duration \|\| 0/,
	'the answer carries a duration or zero');
like($controller, qr/\$info->\{'duration'\}/,
	'an appointment entry\'s info.duration is read');

# --- Save adopts the imports --------------------------------------------------
like($controller, qr/my \$imports = eval \{ decode_json\(\$c->param\('imports_json'\) \/\/ ''\) \}/,
	'Save reads imports_json');
like($controller, qr/&studio_media_import_collect\(\$imports, \$take_location, &studio_take_folder\(\), \\\@files\)/,
	'Save collects the imports against the take folder and the file list');
like($controller, qr/\$uuid =~ \/\\A\[A-Za-z0-9\]\{17\}\\z\//,
	'an import id must be uuid-shaped');
like($controller, qr/File::Spec->file_name_is_absolute\(\$f\)/,
	'an import path must be absolute');
like($controller, qr/my \$abs = Cwd::abs_path\(\$f\)/,
	'an import path is resolved before it is trusted');
like($controller, qr/next unless defined \$abs && -f \$abs && -r \$abs/,
	'an import must name an existing regular file');
like($controller, qr/grep \{ &subs::path_is_under\(\$abs, \$_\) \} \@roots/,
	'an import must stay under the recording folder');
like($controller, qr/next if \$have\{\$uuid\}/,
	'a uuid the song already holds is not added twice');
like($controller, qr/push \@\{\$files\}, \{ f => \$abs, uuid => \$uuid, type => 'recording' \}/,
	'an accepted import joins the file list as a recording');

# --- the client pick mode -----------------------------------------------------
like($markup, qr/id="studio_media_import"[^\n]*aria-pressed="false"/,
	'the Media sheet carries an Import button');
like($markup, qr/id="studio_media_import"[^\n]*<%= &subs::ui\('Import media'\) %>/,
	'the button reads Import media');
like($markup, qr/id="studio_media_import"[^\n]*hint="<%= &subs::ui\('Pick an audio or video file from another window'\) %>"/,
	'the button says what it picks');
like($markup, qr/id="studio_media_pick_status"[^\n]*role="status"/,
	'the sheet has a live status line');
like($media, qr/var studioMediaPick = \{ armed: false, channel: 1, win: '' \}/,
	'the pick state has an armed flag, a channel and its window');
like($media, qr/studioMediaPick\.channel = Number\(view\.selectedChannel\) \|\| 1/,
	'arming captures the selected channel');
like($media, qr/studioPick\(w, '#studio_media_import'\)\.attr\('aria-pressed', 'true'\)/,
	'arming presses the button');
like($media, qr/panel\.addClass\('studio_media_picking'\)/,
	'arming marks the sheet as picking');
like($media, qr/Click an audio or video file to import it into Studio/,
	'arming shows what to click');
like($media, qr/studioPick\(w, '#studio_media_import'\)\.attr\('aria-pressed', 'false'\)/,
	'disarming releases the button');

# --- the capture handler ------------------------------------------------------
like($media, qr/document\.addEventListener\('click', function\(e\) \{/,
	'a native click listener is installed');
like($media, qr/\}, true\);/, 'the listener runs in the capture phase');
like($media, qr/target\.closest\('#studio_media_panel'\)/,
	'a click inside the sheet is left to the sheet');
like($media, qr/\.closest\('\.folders_file, \.track_item, \.file_information'\)/,
	'the three cards that carry media are found');
like($media, qr/node\.hasClass\('folders_file'\)/, 'a Folders row is read');
like($media, qr/node\.hasClass\('track_item'\)/, 'a Music row is read');
like($media, qr/\.file_information'\)/, 'an appointment details card is read');
like($media, qr/\$\(target\)\.closest|var node = \$\(target\)\.closest/,
	'the card is found from the click target');
like($media, qr/file_uuid: trackUuid/, 'a Music row carries its file uuid');
like($media, qr/path: trackFile/, 'a Music row carries its path');
like($media, qr/app: hidden\.length \? hidden\.attr\('app'\) : ''/,
	'a Music row carries its app');
like($media, qr/file_uuid: node\.attr\('file_uuid'\) \|\| ''/,
	'an appointment card carries its file uuid');
like($media, qr/app_uuid: node\.attr\('app_uuid'\) \|\| ''/,
	'an appointment card carries its app uuid');
like($media, qr/source\.type !== 'audio' && source\.type !== 'video'/,
	'only an audio or video candidate is taken');
like($media, qr/e\.preventDefault\(\);[\s\S]*?e\.stopPropagation\(\);/,
	'the source card\'s own press is stopped');
like($media, qr/e\.stopImmediatePropagation\(\)/,
	'the source card\'s handlers never run');
like($media, qr/'\/manager\/studio\/import'/, 'the pick posts to the import route');

# --- the take -----------------------------------------------------------------
like($media, qr/function studioMediaAddTake\(res, ch, win\)/, 'the take is added from the answer');
like($media, qr/el\.className = 'studio_video'/, 'the take is a hidden media element');
like($media, qr/el\.preload = 'auto'/, 'the element preloads its media');
like($media, qr/import: \{ f: res\.f, type: res\.type \}/,
	'the take remembers the file to save');
like($media, qr/studioTakeRequestBuffer\(take\)/, 'the take asks for its buffer');
like($media, qr/studioTakesChanged\(\)/, 'the take marks the song changed');
like($media, qr/studioMediaRows\([^)]*\);/, 'the Media list is rebuilt');
like($media, qr/studioSelectedChannel = ch/, 'the imported take selects its channel');
like($media, qr/Imported ' \+ \(response\.name \|\| 'the file'\) \+ ' into Track ' \+ ch/,
	'the status names the imported file and track');

# One pick imports one file: a success shows the Imported line and then
# releases the armed state, so the next click belongs to Music, an appointment
# or Folders again. The status itself stays visible.
my ($success_block) = $media =~ /(success: function\(response\) \{[\s\S]*?\n\t\terror: function\(xhr\))/;
ok(defined $success_block, 'the import success handler was found');
$success_block = '' unless defined $success_block;
like($success_block, qr/studioMediaAddTake\(response, ch, w\);/, 'the success handler adds the take');
like($success_block, qr/studioMediaRows\(w\);/, 'the success handler rebuilds the list');
like($success_block, qr/studioMediaPickStatus\('Imported '/, 'the success handler shows the Imported status');
like($success_block, qr/studioMediaPickStatus\('Imported '[\s\S]*?studioMediaPickDisarm\(w\);/,
	'a successful import disarms after the Imported status');
unlike($success_block, qr/studioMediaPickStatus\('', '', w\)/,
	'a successful import leaves the Imported status visible');

# --- the sheet stays open and Escape cancels ----------------------------------
like($media, qr/\$\('body'\)\.addEventListener|pointerdown[\s\S]*?if \(studioMediaPick\.armed\) \{ return; \}/,
	'an armed pick keeps the sheet open on an outside press');
like($media, qr/keydown[\s\S]*?if \(studioMediaPick\.armed\) \{[\s\S]*?studioMediaPickDisarm\(studioMediaPick\.win\);[\s\S]*?return;[\s\S]*?studioMediaHide\(\);/,
	'Escape cancels the pick before it hides the sheet');
like($media, qr/studioMediaPickDisarm\(w\);\s*\n\s*studioMediaPickStatus\('', '', w\);\s*\n\s*studioMediaThumbClear\(\)/,
	'hiding the sheet clears an armed pick');

# --- Save posts imports and adopts their uuids --------------------------------
like($controls, qr/imports\.push\(\{ uuid: take\.uuid, f: take\.import\.f, type: kind \}\)/,
	'Save collects a take that carries import');
like($controls, qr/formData\.append\('imports_json', JSON\.stringify\(imports\)\)/,
	'Save posts imports_json only when there is one');
like($controls, qr/'\/file_open\?appt_uuid=' \+ encodeURIComponent\(response\.uuid\)/,
	'the saved take points at the appointment pair');
like($controls, qr/'&file_uuid=' \+ encodeURIComponent\(take\.uuid\)/,
	'the URL names the take uuid');
like($controls, qr/'&app=' \+ encodeURIComponent\(response\.app\)/,
	'the URL names the song app');
like($controls, qr/take\.import = null;/, 'a saved import is not sent twice');
like($controls, qr/if \(take\.track\) \{ take\.track\.src = url; \}/,
	'the take\'s media element follows the URL');

# --- the styles and the help --------------------------------------------------
like($style, qr/\.studio_media_pick_status\s*\{/, 'the status line is styled');
like($style, qr/#studio_media_import\[aria-pressed="true"\]/, 'the armed button is styled');
like($style, qr/#studio_media_panel\.studio_media_picking/, 'the armed sheet is outlined');
like($help, qr/Import arms the sheet: the next audio or video file you click in Music, an appointment\\'s details or Folders/,
	'the help explains the Import button');
like($help, qr/copied into the selected track and appears in the list/,
	'the help says where the file lands');
like($help, qr/Escape cancels the pick before it puts the sheet away/,
	'the help says Escape cancels');
like($help, qr/'Pick an audio or video file from another window'/,
	'the help topic names the button\'s hint');

done_testing();
