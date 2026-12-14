#!/usr/bin/perl
# tests-for: templates/budget/settings.html.ep, public/css/manager.css
use strict;
use warnings;
use Test::More;
use FindBin;

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $tpl_file = "$root/templates/budget/settings.html.ep";
my $css_file = "$root/public/css/manager.css";
ok(-e $tpl_file, 'the budget settings template exists');
ok(-e $css_file, 'the manager stylesheet exists');

my $tpl = slurp($tpl_file);
my $css = slurp($css_file);

like($tpl, qr/id="budget_settings"[^>]*display:\s*none/, 'the configuration panel is closed until the gear is pressed');

my @titles = ($tpl =~ /<h3 class="budget_group_title">([^<]+)<\/h3>/g);
cmp_ok(scalar @titles, '>=', 2, 'the fields sit in named groups') or diag("groups: @titles");
like($tpl, qr/budget_field_label/, 'every field carries its own label above the input');

unlike($tpl, qr/float:\s*left/, 'no floated column pushes fields sideways');
unlike($tpl, qr/style="width:\s*\d/, 'no inline fixed pixel widths on the fields');

like($tpl, qr/config="scope"/, 'the controls keep the config hook the save handler reads');
like($tpl, qr/config="increments"/, 'graph increments keeps its config hook');

like($css, qr/\#budget_settings\s*\{/, 'the panel has its own surface in the stylesheet');
like($css, qr/\.budget_input\s*\{[^}]*width:\s*100%/, 'inputs fill the width of their field');
like($css, qr/\.budget_group\s*\{/, 'a group is drawn as its own block');

# The panel is opened by the gear and its state is remembered across a redraw.
my $js = slurp("$root/public/js/manager/budget.js");
like($js, qr/#budget_settings_toggle/, 'the gear toggles the panel');
like($js, qr/settingsOpen/, 'the open state survives a refresh');

done_testing();
