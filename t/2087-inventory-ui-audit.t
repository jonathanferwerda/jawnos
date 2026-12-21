# tests-for: templates/apps/inventory.html.ep templates/apps/inventory_info.html.ep public/js/manager/inventory.js public/js/manager/inventory/01_charts_evaluation.js public/css/manager.css perl/help/topics_business.pl
# covers:    The Inventory panel's UI audit: the cards, controls, three charts,
#            lookback matrix and period popup sit on theme surfaces instead of
#            inline styles, the trend draws theme ink with a labelled axis and
#            gridlines, the bars reuse the same scale and the budget-status
#            tints, the share wheel centres its legend, hovering any chart
#            names the period and tapping a point opens its cell, and the help
#            topic describes the audited interface.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root template_source js_source help_source);

my $root = repo_root();
my $template = template_source('apps/inventory.html.ep');
my $info = template_source('apps/inventory_info.html.ep');
my $js = js_source('public/js/manager/inventory.js');
my $css = read_file("$root/public/css/manager.css");
my $help = help_source();

# --- the template drops its inline faces ------------------------------------
like($template, qr/class="inventory_cards_section"/, 'the all-time cards sit in their own section');
like($template, qr/class="statistic_card_label"/, 'a card names its label separately from its figure');
like($template, qr/class="statistic_card_value"/, 'the figure is its own element');
like($template, qr/class="inventory_controls"/, 'the controls are a themed card');
like($template, qr/class="inventory_control"/, 'each control is a labelled field');
like($template, qr/class="inventory_chart_card"/, 'each chart sits on its own card');
like($template, qr/class="inventory_chart_head"/, 'a chart card has a header');
like($template, qr/class="inventory_chart_wrap"/, 'the canvas and tooltip share a positioned wrap');
like($template, qr/class="inventory_chart_hint"/, 'the trend names how to read and open a point');
like($template, qr/class="inventory_table_card"/, 'the lookback matrix sits on its own card');
like($template, qr/class="inventory_lookback_table"/, 'the matrix has a scoped table class');
like($template, qr/inventory_row_current/, 'the current row is marked');
like($template, qr/inventory_row_average/, 'the average row is marked');
like($template, qr/inventory_row_total/, 'the total row is marked');
unlike($template, qr/background-color:white/, 'the tooltip no longer forces a white background');
unlike($template, qr/style="display:flex;flex-wrap:wrap;gap:8px;margin:6px 0 10px;"/,
	'the cards no longer carry their layout inline');
unlike($template, qr/border:solid 1px;border-radius:6px;/, 'the card border is styled by the sheet');
unlike($template, qr/style="max-height:360px;overflow:auto;border:solid 1px;/, 'the table box is styled by the sheet');
unlike($template, qr/'Recalculate the budget from the readings.'[^\n]*class=/, 'the control hints stay readable');

# --- the popup uses the same card surface ------------------------------------
like($info, qr/class="statistic_info_head"/, 'the period popup has a header row');
unlike($info, qr/border:solid;background-color:var\(--panel\)/, 'the popup no longer paints its own border');
like($css, qr/\.statistic_info \{[^}]*background-color: var\(--panel\)/s, 'the popup reads the panel surface');

# --- the sheet owns the panel's surfaces -------------------------------------
like($css, qr/\.inventory_details \.statistic_card \{[^}]*background-color: var\(--panel\)/s,
	'a stat card sits on the panel surface');
like($css, qr/\.inventory_details \.inventory_cards_section,[^{]*\.inventory_details \.inventory_chart_card,[^{]*\{[^}]*border: 1px solid var\(--line\)/s,
	'a chart card has the theme line');
like($css, qr/\.inventory_details \.inventory_control_label \{[^}]*color: var\(--ink-muted\)/s,
	'control labels use the muted ink');
like($css, qr/\.inventory_details \.statistic_graph_information \{[^}]*color: var\(--ink\); background-color: var\(--panel\)/s,
	'the chart tooltip is a theme surface');
like($css, qr/\.inventory_details \.inventory_lookback_table thead th \{[^}]*position: sticky/s,
	'the matrix header stays in view');
like($css, qr/\.inventory_details \.inventory_lookback_table[^{]*\{[^}]*font-variant-numeric: tabular-nums/s,
	'the matrix cells align their figures');
like($css, qr/\.inventory_details \.statistic_bars_pie \{[^}]*display: grid/s,
	'the bar and share cards lay out on a grid');

# --- the trend reads the theme and draws an axis -----------------------------
like($js, qr/function inventoryChartInk\(node\)/, 'the charts read the theme ink');
like($js, qr/read\('--inv-ink'/, 'the trend ink comes from the panel palette');
like($js, qr/function inventoryFormatValue/, 'a value formats in its measure');
like($js, qr/function inventoryTicks\(/, 'the axis chooses round ticks');
like($js, qr/function statisticLineModel\(data, unit\)/, 'the trend builds a model once');
like($js, qr/function statisticLinePaint\(g, mark, hover\)/, 'the trend paints from its model');
like($js, qr/inventoryRoundTop/, 'the bars have rounded tops');
like($js, qr/setLineDash\(\[4, 4\]\)/, 'the auto-calc pace is a dashed line');
like($js, qr/function statisticBarsPaint\(g, hover\)/, 'the bars have their own painter');
like($js, qr/function statisticBarsModel\(/, 'the bars build a model from the same series');
like($js, qr/statisticBarsPaint\(g, -1\)/, 'the bars register their first draw');
like($js, qr/inventoryTone\(container, p\.budget\)/, 'a bar reads its budget-status tint');
like($js, qr/inventory_status_by_colour/, 'the old CSS colour names map to the status tints');
unlike($js, qr/#1b1b1b/, 'the trend no longer paints dark-theme-invisible text');
unlike($js, qr/rgba\(255,255,255,\.85\)/, 'and no longer draws a white halo on the dark panel');
unlike($js, qr/ctx\.fillStyle = data\.settings\.colour/, 'the trend no longer fills with the raw app colour');

# --- the share wheel and the hover/tap handlers ------------------------------
like($js, qr/function statisticPieSlices\(data, unit, mode\)/, 'the wheel slices come from one model');
like($js, qr/function statisticPiePaint\(g\)/, 'the wheel repaints from its model');
like($js, qr/g\.statistic_pie_slices = geometry/, 'the wheel keeps its slice geometry for the pointer');
like($js, qr/var shift = Math\.max\(0, Math\.round\(\(wide - groupW\) \/ 2\)\);/, 'the wheel and legend centre in the card');
like($js, qr/\$\(document\)\.on\('mousemove touchmove', '\.statistic_bars'/, 'bars answer the pointer');
like($js, qr/\$\(document\)\.on\('mousemove touchmove', '\.statistic_pie'/, 'the wheel answers the pointer');
like($js, qr/function inventoryTipHtml\(data, p, scope, display, node\)/, 'one tooltip builder names period, value and target');
like($js, qr/inventoryUiText\('Target'\)/, 'the tooltip names the budget target');
like($js, qr/function inventoryPeriodName\(ts\)/, 'a tooltip period reads as the matrix row label');
like($js, qr/inventoryPeriodName\(p\.ts\)/, 'and the tooltip title uses it');
like($js, qr/cell\.trigger\('click'\)/, 'tapping a chart point opens its table cell');
like($js, qr/formatted_target/, 'the tooltip reads the budget target from the cell');

# --- the help topic describes the audit --------------------------------------
like($help, qr/The Trend, By period and Share charts share one themed surface/,
	'the help topic names the three charts and their shared surface');
like($help, qr/hovering any drawing names the exact dates/,
	'and describes the hover readout');
like($help, qr/tapping a point or a bar opens that period/,
	'and the tap-to-open gesture');
like($help, qr/verified => '2026-12-21'/, 'the topic carries the audit date');

done_testing();
