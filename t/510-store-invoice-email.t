# tests-for: lib/JawnOS/Manager/Part36.pm lib/JawnOS/Controller/store_misc.pm lib/JawnOS/Controller/manager_mail2.pm templates/mail/email_compose.html.ep public/js/mailbox.js public/css/store.css perl/help/topics_business.pl
# covers:    The Store's invoice letter. The compose is a themed drawer with a
#           heading, the template list is the invoice's own, and one built-in
#           template plus $self->amount/date/due_date/store_name let an invoice
#           be filled and sent before anyone writes a template. The drawer also
#           stops painting the app's stored title-bar colour under the form.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;
use JawnOSTest;
use Time::Piece;

my $root = repo_root();
sub source { return read_file("$root/" . $_[0]) }

my $part36  = source('lib/JawnOS/Manager/Part36.pm');
my $store   = source('lib/JawnOS/Controller/store_misc.pm');
my $mail    = source('lib/JawnOS/Controller/manager_mail.pm');
my $mail2   = source('lib/JawnOS/Controller/manager_mail2.pm');
my $compose = source('templates/mail/email_compose.html.ep');
my $js      = source('public/js/mailbox.js');
my $css     = source('public/css/store.css');
my $help    = source('perl/help/topics_business.pl');

# --- what an invoice can say about itself -----------------------------------
like($part36, qr/\$lookup eq 'amount' && \$numbers && defined \$numbers->\{'total'\}/,
	'an amount is the invoice total through the paper formatter');
like($part36, qr/return &subs::price_formatter\(\$numbers->\{'total'\}\);/,
	'and it carries the money sign the attachment prints');
like($part36, qr/\$lookup eq 'balance_due' && \$numbers && defined \$numbers->\{'balance'\}/,
	'a balance_due is the unpaid part');
like($part36, qr/\$lookup eq 'date' \|\| \$lookup eq 'due_date'/,
	'the invoice date and due date are named');
like($part36, qr/my \$due = &subs::setting_grabber\(\{ app => 'me', setting => 'payment_due_date' \}\);/,
	'the due date comes from the Store setting');
like($part36, qr/\$when = &subs::ago_calc\(\$due, \$when\);/,
	'and is measured from the invoice itself');
like($part36, qr/\$lookup eq 'store_name'/,
	'the house name is a variable too');
like($part36, qr/return \(defined \$store && length \$store\) \? &subs::format_name\(\$store\) : undef;/,
	'an empty house name leaves the token waiting instead of erasing it');
like($part36, qr/due_date store_name/,
	'the variable legend lists the date, due date and store name');

# --- the compose is the invoice's own ---------------------------------------
like($store, qr/purpose => \$type,/, 'the Store tells the compose which kind of paper it is');
like($store, qr/compose_title => \$compose_title,/, 'and gives the drawer a heading');
like($store, qr/my \$document_id = \$printer->\{'id'\} \|\| '';/,
	'the heading is the document number');
like($store, qr/\$document_id =~ s\/<br/,
	'a multi-document number is flattened for a one-line heading');
like($store, qr/magic_vars => 'document:' \. \$uuid \. ',customer:' \. \$cx_uuid/,
	'the letter still answers for the invoice and its customer');
like($mail, qr/purpose => '',\s*compose_title => ''/s,
	'the plain Email compose passes the shared template its own empty purpose and title');

# --- the built-in invoice template ------------------------------------------
like($mail2, qr/\$uuid \/\/ ''\) eq 'invoice-builtin'/, 'the template route knows the built-in');
like($mail2, qr/subject => 'Invoice \$self->id; from \$self->store_name;'/,
	'its subject names the invoice and the house');
like($mail2, qr/name => &subs::ui\('Invoice \(built-in\)'\)/,
	'its name is translated like the option label');
for my $field (qw/name id amount due_date store_name/) {
	like($mail2, qr/\$self->$field;/, "the built-in body uses \$self->$field;");
}

# --- the compose offers the right templates ---------------------------------
like($compose, qr/my \$compose_purpose = defined \$purpose \? \$purpose : '';/,
	'the compose knows its purpose');
like($compose, qr/grep \{ \(\$_->\{'purpose'\} \|\| ''\) eq \$compose_purpose \}/,
	'saved templates are narrowed to that purpose');
like($compose, qr/\{ uuid => 'invoice-builtin', name => &subs::ui\('Invoice \(built-in\)'\) \}/,
	'an invoice always offers the built-in');
like($compose, qr/class="email_compose_title"/, 'the heading is drawn in the compose bar');
like($compose, qr/class="email_attachment_add_cell"/,
	'the Add control sits in its own cell, not loose in the attachment row');
like($compose, qr/class="email_attachment_dialog"/,
	'and its picker stays inside that cell');

# --- choosing a template is not a new draft ---------------------------------
like($js, qr/if \(i === 'uuid' \|\| i === 'name' \|\| i === 'purpose'\) \{ return; \}/,
	'the template handler does not overwrite the draft uuid');

# --- the drawer follows the theme -------------------------------------------
like($css, qr/\.wind\[app="store"\] \.window_drawer \{ background-color: var\(--window, var\(--panel\)\) !important; \}/,
	'the Store drawer takes the theme surface, not the app colour');
like($css, qr/\.wind\[app="store"\] \.window_drawer_contents \{[^}]*min-height: 100%/s,
	'the contents fill the drawer so no colour shows below the form');
like($css, qr/\.wind\[app="store"\] \.email_compose_form \{[^}]*max-width: 780px/s,
	'the letter is a centred card');
like($css, qr/\.wind\[app="store"\] \.email_compose_bar \.email_send \{[^}]*var\(--accent/s,
	'Send takes the theme accent');
unlike($css, qr/lightgreen|#ddf4cf/i, 'no stored green is painted by the sheet');

# --- the help describes it ---------------------------------------------------
like($help, qr/Email opens the same document as a letter in a drawer/,
	'the Store help names the email drawer');
like($help, qr/built-in template - customer name, invoice number, amount and due date/,
	'and the built-in invoice template');
like($help, qr/its Template list holds the invoice templates/,
	'and the purpose-filtered list');

# --- what the names actually answer for a real invoice ----------------------
require "$root/lib/JawnOS/Manager/Part36.pm";
{
	package FakeInvoiceRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { return $_[0]->{'rows'} }
	package main;

	my $now = 1_800_000_000_000;
	my $invoice = {
		uuid => 'invoice-1', app => 'customer_app', type => 'invoice', timestamp => $now,
		data => '{"id":"I-1001","numbers":{"total":123.45,"balance":23.45}}'
	};
	no warnings 'redefine';
	local *subs::db_select = sub { return FakeInvoiceRows->new([$invoice]) };
	local *subs::db_query = sub { return FakeInvoiceRows->new([$invoice]) };
	local *subs::setting_grabber = sub {
		my ($s) = @_;
		return '+30d' if ($s->{'setting'} || '') eq 'payment_due_date';
		return 'Bluewater' if ($s->{'setting'} || '') eq 'store_name';
		return undef;
	};
	local *subs::price_formatter = sub { return sprintf('$%.2f', $_[0]) };
	local *subs::ago_calc = sub { return $_[1] + (30 * 24 * 60 * 60 * 1000) };
	local *subs::format_name = sub { return $_[0] };
	local *subs::rightNow = sub { return $now };

	my $ctx = Manager::text_area_context('document:invoice-1,customer:cx-customer');
	is(Manager::text_editor_context_value($ctx, 'amount'), '$123.45',
		'amount is the invoice total, formatted like the paper');
	is(Manager::text_editor_context_value($ctx, 'balance_due'), '$23.45',
		'balance_due is the unpaid part');
	is(Manager::text_editor_context_value($ctx, 'id'), 'I-1001',
		'the invoice number is still answered');
	is(Manager::text_editor_context_value($ctx, 'store_name'), 'Bluewater',
		'store_name is the house name');
	is(Manager::text_editor_context_value($ctx, 'date'),
		localtime($now / 1000)->strftime('%b %d %Y'),
		'date is the invoice date');
	is(Manager::text_editor_context_value($ctx, 'due_date'),
		localtime(($now + (30 * 24 * 60 * 60 * 1000)) / 1000)->strftime('%b %d %Y'),
		'due_date is the Store offset from the invoice date');
}

done_testing();
