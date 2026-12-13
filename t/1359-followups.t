# tests-for: public/js/mailbox.js public/js/manager/office.js public/js/manager/office/08_writer.js templates/apps/office_app.html.ep perl/help/topics_apps.pl perl/help/topics_mail.pl
# covers:    the mailbox History label names the email account in every interface
#            language (the section attribute, not its translated words), and the
#            Writer's kept unsaved text offers Discard on the same notice the
#            sheet and deck use, clearing the text draft rather than a document
#            model.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

my $mailbox = source('public/js/mailbox.js');
my $office = source('public/js/manager/office.js');
my $writer = source('public/js/manager/office/08_writer.js');
my $help_apps = source('perl/help/topics_apps.pl');
my $help_mail = source('perl/help/topics_mail.pl');
my $office_tpl = source('templates/apps/office_app.html.ep');

# --- the mailbox label names the account ------------------------------------
like($mailbox, qr/function mailDraftLabel\(el\)/, 'the composer has one History label');
like($mailbox, qr/active\.attr\('section'\)/, 'the label reads the section attribute, not its translated words');
like($mailbox, qr/sectionKey == 'email' && email/,
	'and names the email account in the email section');
like($mailbox, qr/return \(section \|\| 'email'\) \+ ' · ' \+ email/,
	'section and account together');
like($help_mail, qr/The History label names the email account in the email section/,
	'the Mailbox help explains the label');

# --- the Writer notice discards the kept text draft -------------------------
like($office, qr/function officeLocalCopyNotice\(message, key, win, clear\)/,
	'the notice takes a clear callback');
like($office, qr/if \(typeof clear === 'function'\) \{ clear\(\); \}/,
	'and uses it before the document-model clear');
like($office, qr/jawnosDocClear\(key\)/, 'the sheet and deck keep the model clear');
like($writer, qr/officeLocalCopyNotice\(/, 'the Writer shows the notice');
like($writer, qr/jawnosTextDraftClear\(key\)/, 'whose Discard clears the text draft');
like($writer, qr/officeLocalCopyNotice\('', '', null\)/, 'and a successful save takes it away');
like($help_apps, qr/Discard on the notice throws that kept draft away/,
	'the Office help explains the Writer Discard');

# --- the notice sits above the editor, not over it ---------------------------
like($office_tpl, qr/#office #office_local_notice \{\s*position: static;/,
	'the kept-copy notice is in the flow, not an overlay');
my $notice_at = index($office_tpl, 'id="office_local_notice"');
my $preview_at = index($office_tpl, 'id="office_preview"');
ok($notice_at >= 0 && $preview_at >= 0 && $notice_at < $preview_at,
	'and the markup places it above the preview, so a short window cannot cover the editor');

done_testing();
