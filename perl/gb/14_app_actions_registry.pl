package gb;
use strict;
use warnings;
no warnings 'once';

# Build the runtime app-action registry (@gb::app_actions) from the generated
# static data, keeping the speech coderefs where they are authorable.
#
# scripts/jawncode_emit_registry.pl writes perl/gb/app_actions_generated.pl from
# @gb::app_actions_fallback (the hand-written rows in perl/gb/03 and 09..13). The
# generated file carries data only: app, do, kind, method, route, params,
# required, confirm, desc and a `speaks` marker. Speech is code, so it is never
# serialized; the coderefs stay in the hand-written fallback rows and this loader
# merges them back in by "app/do".
#
# The default is the generated data. The hand-written rows are the fallback when
# the generated file is absent, so a checkout that has not run the emitter still
# boots. t/631 compares the merged registry to the fallback row by row and pins
# the count; a mismatch there means the generated file is stale.

# 'app/do' => the row's speech coderef, taken from the hand-written rows.
our %app_action_speech;

# Where @gb::app_actions came from: 'generated' or 'fallback' (read by t/631).
our $app_actions_source = 'fallback';

foreach my $row (@gb::app_actions_fallback) {
	next unless ref $row eq 'HASH';
	my $app = $row->{app} // '';
	my $do  = $row->{do}  // '';
	next unless length $app && length $do;
	$app_action_speech{ $app . '/' . $do } = $row->{speech}
		if ref $row->{speech} eq 'CODE';
}

our @app_actions_generated;
my $generated_file = './perl/gb/app_actions_generated.pl';

if (-f $generated_file) {
	require $generated_file;
}

if (@app_actions_generated) {
	my @rows;
	foreach my $generated (@app_actions_generated) {
		next unless ref $generated eq 'HASH';
		my %row = %{$generated};
		my $key = ($row{'app'} // '') . '/' . ($row{'do'} // '');
		if ($row{'speaks'} && ref $app_action_speech{$key} eq 'CODE') {
			$row{'speech'} = $app_action_speech{$key};
		}
		delete $row{'speaks'};
		push @rows, \%row;
	}
	@gb::app_actions = @rows;
	$app_actions_source = 'generated';
}
else {
	@gb::app_actions = @gb::app_actions_fallback;
	$app_actions_source = 'fallback';
}

1;
