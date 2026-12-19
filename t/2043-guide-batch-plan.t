# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Accessibility.pm perl/help.pl perl/help/topics_people.pl perl/help/topics_functions.pl docs/guide-contract.md
# covers:    The Guide's program path calls the app-agnostic batch-plan engine
#            before flattening/staging: a Budget batch is normalized and its
#            preview rides the single confirmation; a registered fake Studio
#            handler shows the engine is not ledger-specific; resume runs the
#            prepared steps in order; an invalid batch returns an error and is
#            never staged; the screen-context summary appends signed Koho and
#            Libro ledger rows (capped) and leaves other packages unchanged; the
#            contract and legacy prompts carry the batch-plan guidance.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Domain/Loader.pm';
require 'JawnOS/Domain/BatchPlan.pm';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';

subs::preload('accessibility_screen_context_summary');

package BatchPlanTestController;
sub new { return bless {}, shift }
sub param { return undef }
sub session { return undef }
package main;

sub controller { return BatchPlanTestController->new }

# ---- a Budget batch prepares, previews and stages once ----------------------
{
	my (@calls, @staged);
	my $c = controller();
	local *subs::setting_grabber = sub { return 'on' };
	local *subs::guide_rule_confirmation_waived = sub { return 0 };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		my $write = ($app eq 'budget' && $do =~ /^(?:record_spend|pay_bill|record_payable)$/) ? 1 : 0;
		return { app => $app, do => $do, kind => $write ? 'write' : 'read', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($ctl, $action, $opts) = @_;
		push @calls, {
			app => ($action->{'app'} // ''),
			do => ($action->{'do'} // ''),
			params => { %{ $action->{'params'} || {} } },
		};
		return { ok => 1, speech => 'recorded ' . ($action->{'do'} // '') };
	};
	local *Manager::app_action_pending_store = sub {
		my ($opts, $payload) = @_;
		push @staged, $payload;
		return 'a' x 24;
	};

	my $steps = [
		{ action => 'app', app => 'budget', do => 'record_spend', params => {
			movement => ' income ', account => ' koho ', app => ' pay_later ', total => '+$215.00',
		} },
		{ action => 'app', app => 'budget', do => 'record_spend', params => {
			movement => 'expense', account => 'koho', app => 'pay_later', total => '$15.00',
		} },
	];
	my $held = Manager::_guide_program_execute($c,
		{ action => 'program', steps => $steps }, { voice => 1 });
	is($held->{'ok'}, 0, 'a write batch is not run before confirmation');
	ok($held->{'confirm'}, 'it asks for one confirmation');
	is($held->{'staged'}, 'a' x 24, 'the whole list is staged under one key');
	like($held->{'speech'} // '',
		qr/I can plan: income \$215\.00 to koho \(pay_later\); expense \$15\.00 from koho \(pay_later\)\. Confirm that and I will run them in order\./,
		'the confirmation carries the normalized batch preview');
	is(scalar @staged, 1, 'exactly one pending row is stored');
	is($staged[0]{'kind'}, 'program', 'the row keeps the program kind');
	is($staged[0]{'action'}, 'program', 'and the program action');
	is(scalar @{ $staged[0]{'steps'} || [] }, 2, 'the row carries the whole list');
	is($staged[0]{'steps'}[0]{'params'}{'total'}, 215, 'the income total is normalized positive');
	is($staged[0]{'steps'}[1]{'params'}{'total'}, -15, 'the expense total is normalized negative');
	is($staged[0]{'steps'}[0]{'params'}{'account'}, 'koho', 'scalar params are trimmed');
	is($staged[0]{'steps'}[0]{'params'}{'movement'}, 'income', 'movement is normalized');
	is($steps->[0]{'params'}{'total'}, '+$215.00', 'the caller\'s steps are not mutated');
	is_deeply(\@calls, [], 'no step ran before the yes');

	my $ran = Manager::_guide_program_execute($c,
		{ action => 'program', steps => $staged[0]{'steps'} }, { voice => 1, resume => 1 });
	is($ran->{'ok'}, 1, 'the prepared program resumes');
	is($ran->{'steps'}, 2, 'both steps ran');
	is(scalar @calls, 2, 'the executor ran both prepared app steps');
	is($calls[0]{'app'} . '/' . $calls[0]{'do'}, 'budget/record_spend', 'in the person\'s order');
	is($calls[0]{'params'}{'total'}, 215, 'the first prepared total runs');
	is($calls[1]{'params'}{'total'}, -15, 'the second prepared total runs');
	like($ran->{'speech'} // '', qr/recorded record_spend.*recorded record_spend/,
		'both results are reported');
}

# ---- an app-agnostic fake batch handler prepares the same way --------------
{
	subs::batch_plan_register('studio', 'playback_capture', {
		normalize => sub {
			my ($params) = @_;
			my $name = $params->{'name'} // '';
			return { ok => 0, error => 'A capture needs a name.' } unless length $name;
			$params->{'name'} = uc $name;
			$params->{'seconds'} = 0 + ($params->{'seconds'} // 0);
			return { ok => 1, params => $params };
		},
		label => sub {
			my ($params) = @_;
			return 'capture ' . $params->{'name'} . ' for ' . $params->{'seconds'} . 's';
		},
	});
	my (@calls, @staged);
	my $c = controller();
	local *subs::setting_grabber = sub { return 'on' };
	local *subs::guide_rule_confirmation_waived = sub { return 0 };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'write', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		my ($ctl, $action) = @_;
		push @calls, ($action->{'app'} // '') . '/' . ($action->{'do'} // '');
		return { ok => 1, speech => 'captured' };
	};
	local *Manager::app_action_pending_store = sub {
		my ($opts, $payload) = @_;
		push @staged, $payload;
		return 'b' x 24;
	};
	my $steps = [
		{ action => 'app', app => 'studio', do => 'playback_capture',
			params => { name => 'take one', seconds => '12' } },
	];
	my $held = Manager::_guide_program_execute($c,
		{ action => 'program', steps => $steps }, { voice => 1 });
	ok($held->{'confirm'}, 'the fake app batch is staged once');
	like($held->{'speech'} // '', qr/I can plan: capture TAKE ONE for 12s\. Confirm that and I will run them in order\./,
		'the fake handler preview reaches the confirmation');
	is($staged[0]{'steps'}[0]{'params'}{'name'}, 'TAKE ONE', 'the fake handler normalized its step');
	is($staged[0]{'steps'}[0]{'params'}{'seconds'}, 12, 'and its numeric field');
	is_deeply(\@calls, [], 'nothing ran before the yes');
}

# ---- an invalid batch fails before anything is staged -----------------------
{
	my (@calls, @staged);
	my $c = controller();
	local *subs::setting_grabber = sub { return 'on' };
	local *subs::guide_rule_confirmation_waived = sub { return 0 };
	local *help::app_action_find = sub {
		my ($app, $do) = @_;
		return { app => $app, do => $do, kind => 'write', desc => "$do $app" };
	};
	local *Manager::app_action_execute = sub {
		push @calls, 1;
		return { ok => 1, speech => 'ran' };
	};
	local *Manager::app_action_pending_store = sub {
		push @staged, $_[1];
		return 'c' x 24;
	};
	my $bad = Manager::_guide_program_execute($c, {
		action => 'program',
		steps => [
			{ action => 'app', app => 'budget', do => 'pay_bill', params => { account => 'koho' } },
		],
	}, { voice => 1 });
	ok(!$bad->{'ok'}, 'an invalid batch is refused');
	like($bad->{'error'} // '', qr/^Step 1:/, 'the error names the step');
	like($bad->{'error'} // '', qr/bill/i, 'and explains the missing value');
	is($bad->{'failed_step'}, 1, 'failed_step is filled when the step is identifiable');
	is($bad->{'confirm'}, undef, 'it is not a confirmation');
	is(scalar @staged, 0, 'nothing is staged');
	is(scalar @calls, 0, 'nothing runs');
}

# ---- screen context appends signed Koho/Libro ledger rows -------------------
{
	my $koho_text = "December 18, 2026\n"
		. "E-Transfer From: Jonathan Ferwerda 12:40 pm • Other +\$215.00\n"
		. "Pay Later Fee Payment 12:40 pm • Other \$15.00\n";
	my $summary = subs::accessibility_screen_context_summary({
		package => 'ca.koho', window_title => 'Koho', line_count => 3, text => $koho_text,
	});
	like($summary,
		qr/Ledger rows read from this screen \(bare \$ on Koho is money out; \+\$ is money in\):/,
		'the Koho summary explains the sign convention');
	like($summary, qr/^2026-12-18 E-Transfer From: Jonathan Ferwerda \+215\.00 \(Transfer\)$/m,
		'the credit row carries a plus sign and Transfer tag');
	like($summary, qr/^2026-12-18 Pay Later Fee Payment -15\.00$/m,
		'the bare spending row carries a minus sign');
	like($summary, qr/12:40 pm/, 'the existing visible text is still present');

	my $libro = subs::accessibility_screen_context_summary({
		package => 'ca.libro.android', window_title => 'Libro',
		text => "December 18, 2026\nEFTPOS Flash Purchase; Dairy Mart-\$53.10\$22.94\n",
	});
	like($libro, qr/^2026-12-18 EFTPOS Flash Purchase; Dairy Mart -53\.10$/m,
		'Libro rows are appended with their signed amount');

	my $notes = subs::accessibility_screen_context_summary({
		package => 'com.example.notes', window_title => 'Notes', text => $koho_text,
	});
	unlike($notes, qr/Ledger rows read from this screen/,
		'a non-ledger package gets no ledger block');
	my $koho_trimmed = $koho_text;
	$koho_trimmed =~ s/\s+$//;
	is($notes, "On the phone's screen: Notes (com.example.notes).\n$koho_trimmed",
		'and keeps the unchanged header and visible text');

	my $empty = subs::accessibility_screen_context_summary({
		package => 'ca.koho', window_title => 'Koho', text => "not a statement\n",
	});
	unlike($empty, qr/Ledger rows read from this screen/,
		'a screen with no parsed rows appends nothing');

	my @rows = map { sprintf('Row %02d 12:40 pm • Other $%d.00', $_, $_) } 1 .. 25;
	my $many = subs::accessibility_screen_context_summary({
		package => 'ca.koho', window_title => 'Koho',
		text => "December 18, 2026\n" . join("\n", @rows) . "\n",
	});
	my @ledger = $many =~ /^2026-12-18 /mg;
	is(scalar @ledger, 20, 'the ledger block is capped at 20 rows');

	my @long = map {
		sprintf('Row %02d %s 12:40 pm • Other $%d.00', $_, 'x' x 200, $_)
	} 1 .. 25;
	my $bounded = subs::accessibility_screen_context_summary({
		package => 'ca.koho', window_title => 'Koho',
		text => "December 18, 2026\n" . join("\n", @long) . "\n",
	});
	cmp_ok(length($bounded), '<=', 7000, 'the whole summary stays bounded with long rows');
}

# ---- prompt carries the batch-plan guidance ---------------------------------
{
	local *help::learned_tool_lines = sub { return '' };
	local *help::live_ability_lines = sub { return '' };
	local *help::prompt_rules = sub { return '' };
	local *subs::setting_grabber = sub { return undef };
	local *subs::guide_contract_candidates = sub { return { ok => 1, candidates => [] } };

	my $contract = help::guide_contract_prompt('guide', '', 'principal', '', 0);
	like($contract, qr/Use plan when one sentence asks for several things/,
		'the contract prompt keeps the pinned plan phrase');
	like($contract, qr/several app writes or a batch/, 'it covers several app writes and batches');
	like($contract, qr/validated and previewed before the one confirmation/,
		'and names validation and preview before the confirmation');
	like($contract, qr/screen_context or accounting_query/,
		'and routes unknown values to screen_context or accounting_query');
	like($contract, qr/never invent an advance or fee amount from memory/i,
		'and forbids inventing advance or fee amounts');

	my $legacy = help::actions_prompt(undef, 0, '');
	like($legacy, qr/several app writes or a batch/, 'the legacy program rule covers batches');
	like($legacy, qr/validated and previewed before the one confirmation/,
		'and names validation and preview');
	like($legacy, qr/screen_context or accounting_query/,
		'and names the resolving reads');
	like($legacy, qr/never invent an advance or fee amount from memory/i,
		'and forbids inventing advance or fee amounts');

	my $slurp = sub {
		my ($rel) = @_;
		open(my $fh, '<', root() . '/' . $rel) or die "read $rel: $!\n";
		local $/;
		my $text = <$fh>;
		close $fh;
		return defined $text ? $text : '';
	};
	like($slurp->('perl/help/topics_people.pl'), qr/batch plan/i,
		'the Accounting help topic describes batch plans');
	like($slurp->('perl/help/topics_functions.pl'), qr/batch plan/i,
		'the Guide help topic describes batch plans');
}

done_testing();
