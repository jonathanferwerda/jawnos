# tests-for: public/js/manager/design/04_analysis.js public/js/manager/design.js
# covers:    Slice 5b: the Design analysis panel part. The panel is a thin client for
#            POST /manager/design/kernel (subs::design_kernel_handle): it calls the
#            registry/params/param_set/run/recompute/stale/derived_write/rules/
#            variant(clone,set_param,compare,keep,discard)/summary ops, renders every
#            quantity from the server `display` string with no unit math or formula in
#            JS, shows derived values as read-only, and is named in the design.js
#            [[js-split]] manifest.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $js = read_file("$root/public/js/manager/design/04_analysis.js");
my $index = read_file("$root/public/js/manager/design.js");

# --- the kernel client --------------------------------------------------------
like($js, qr{url: '/manager/design/kernel'}, 'the panel posts to the single kernel route');
like($js, qr/data: \{ request: JSON\.stringify\(req\) \}/, 'the request is JSON in the form param request');
like($js, qr/req\.session = .*designSession/, 'the request carries the shared project session uuid');
like($js, qr/req\.document = designDoc\(\)/, 'an unsaved design sends its in-memory document');
like($js, qr/function designKernelCall\(op, extra, done\)/, 'one helper shapes { op, session, ... } calls');
like($js, qr/designKernelCall\('params'/, 'refresh asks for the parameters');
like($js, qr/designKernelCall\('param_set'/, 'a parameter edit calls param_set');
like($js, qr/designKernelCall\('recompute'/, 'the recompute button calls recompute');
like($js, qr/designKernelCall\('derived_write'/, 'a derived edit attempt calls derived_write');
like($js, qr/designKernelCall\('rules'/, 'the rules list calls rules');
like($js, qr/designKernelCall\('summary'/, 'the summary button calls summary');
like($js, qr/sub: 'clone'/, 'variant clone sends sub clone');
like($js, qr/sub: 'set_param'/, 'variant input change sends sub set_param (the kernel addition)');
like($js, qr/sub: 'compare'/, 'variant compare sends sub compare');
like($js, qr/sub: 'keep'/, 'variant keep sends sub keep');
like($js, qr/sub: 'discard'/, 'variant discard sends sub discard');

# --- quantities come from the server display string, never unit math ----------
like($js, qr/function designQuantityText\(quantity\)/, 'one function renders a quantity');
like($js, qr/quantity\.display != null/, 'a quantity is shown from the server display string');
unlike($js, qr/25\.4|0\.0254|2\.54|1000\s*\*|\*\s*1000/, 'no unit conversion table lives in the panel');
unlike($js, qr/function design(?:Convert|UnitMath|Formula)/, 'no conversion or formula helper is defined in JS');
like($js, qr/designQuantityText\(row\.a\)/, 'the compare A column renders the quantity display');
like($js, qr/designQuantityText\(row\.b\)/, 'the compare B column renders the quantity display');
like($js, qr/designQuantityText\(row\.delta\)/, 'the compare delta renders the server delta display');
like($js, qr/designPercentText\(row\.percent\)/, 'the compare percent renders the server percent');

# --- the panel shape ----------------------------------------------------------
like($js, qr/id="design_analysis"/, 'the panel injects its own analysis group into the rail');
like($js, qr/id="design_analyses"/, 'it lists derived analyses');
like($js, qr/id="design_rules"/, 'it lists rule results');
like($js, qr/id="design_variants"/, 'it lists variants');
like($js, qr/id="design_summary"/, 'it previews the summary sheet');
like($js, qr/id="design_variant_delta"/, 'it has a variant compare delta table');
like($js, qr/getElementById\('design_params'\)/, 'parameters render into the template’s #design_params block');
like($js, qr/designAnalysisBadge|design_analysis_badge/, 'each analysis shows a badge');
like($js, qr/designT\('Stale'\)/, 'the stale badge is labelled');
like($js, qr/designT\('Current'\)/, 'the current badge is labelled');
like($js, qr/design_analysis_recompute/, 'a record offers recompute');
like($js, qr/rec\.assumptions/, 'record assumptions are rendered');
like($js, qr/rec\.outputs/, 'record outputs are rendered');
like($js, qr/rec\.inputs/, 'record inputs are rendered');
like($js, qr/rule\.messages/, 'rule messages are rendered');
like($js, qr/rule\.severity/, 'rule severity is rendered');
like($js, qr/summary\.passed/, 'the rules summary renders server counts');
like($js, qr/sheet\.disclaimers/, 'the summary sheet renders its disclaimers');
like($js, qr/sheet\.parameters/, 'the summary sheet renders its parameters');
like($js, qr/sheet\.analyses/, 'the summary sheet renders its analyses');
like($js, qr/sheet\.rules/, 'the summary sheet renders its rules');
like($js, qr/sheet\.variants/, 'the summary sheet renders its variants');

# --- derived values are read-only ---------------------------------------------
like($js, qr/class="design_derived_value"[^>]*readonly/, 'a derived output field is a read-only input');
like($js, qr/class="design_derived_value"[^>]*aria-label=/, 'a derived output field carries an aria-label');
like($js, qr/derived_read_only/, 'the derived_write refusal is named');
like($js, qr/Derived values are read-only/, 'the person sees the refusal reason');

# --- the controls are wired ---------------------------------------------------
for my $control (qw(
	design_analysis_refresh design_param_set design_param_edit design_analysis_recompute
	design_derived_try design_rules_run design_variant_clone design_variant_set
	design_variant_compare design_variant_keep design_variant_discard design_analysis_summary
)) {
	like($js, qr/\.on\('click',\s*'\.\Q$control\E'/, "the $control control has a click handler");
}

# --- the manifest names the part (t/63) --------------------------------------
like($index, qr{04_analysis\.js - the analysis, rules and variants panel},
	'the design.js [[js-split]] manifest names 04_analysis.js');

# --- it is loaded after the shell, which supplies designT/designDoc/designStatus ---
like($js, qr/typeof designStatus === 'function'/, 'the panel uses the shell status helper when present');
like($js, qr/typeof designDoc === 'function'/, 'the panel reads the document through the shell');
like($js, qr/typeof designSession === 'function'/, 'the panel reads the session through the shell');

done_testing();
