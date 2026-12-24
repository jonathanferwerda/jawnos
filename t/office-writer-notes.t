# tests-for: public/js/manager/office/08_writer.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Writer comments and footnotes are shown read-only through the
#            Notes panel: the toolbar button, the model.notes render, the empty
#            state, and the help/roadmap wording.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

my $writer = slurp('public/js/manager/office/08_writer.js');
like($writer, qr/officeWriterToolbarButton\('office_writer_notes', jawnosT\('Notes'\)\)/,
	'the Writer toolbar carries the Notes control');
like($writer, qr/className = 'office_writer_notes_panel office_sheet_variables_panel'/,
	'and its panel');
like($writer, qr/function officeWriterNotesPopulate\(\)/, 'the notes render helper exists');
like($writer, qr/Array\.isArray\(state\.model\.notes\)/, 'it reads the model notes');
like($writer, qr/kind === 'comment'[\s\S]*jawnosT\('Comment'\)/, 'a comment is labelled Comment');
like($writer, qr/kind === 'footnote'[\s\S]*jawnosT\('Footnote'\)/, 'a footnote is labelled Footnote');
like($writer, qr/if \(note\.author\)/, 'the author is shown when present');
like($writer, qr/jawnosT\('No notes in this document\.'\)/, 'an empty panel says so');
like($writer, qr/\$\(document\)\.on\('click', '#office_writer_mount \.office_writer_notes'/,
	'the Notes button toggles the panel');
like($writer, qr/officeWriterNotesPopulate\(\);\n\tif \(typeof officeAttachPinchZoom/,
	'the render fills the notes panel');

my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Notes', 'Comment', 'Footnote'/, 'the Office controls list the Notes labels');
like($help, qr/Notes in the Writer toolbar shows the comments and footnotes imported/,
	'the topic explains the read-only notes');
like(slurp('docs/office-roadmap.md'), qr/Writer notes \(2026-12-23\)/,
	'the roadmap records the notes panel');

done_testing();
