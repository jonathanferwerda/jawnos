package help;
use strict;
use warnings;
no warnings 'once';

# GENERATED FILE - do not edit by hand. Written by
# scripts/jawncode_emit_registry.pl from %help::CAPABILITY_POLICY. Data only:
# the cross-cutting policy rows, in @CAPABILITY_POLICY_ORDER, read by
# help::capability_policy. Regenerate and verify with:
#   perl scripts/jawncode_emit_registry.pl --policy-module-out perl/gb/capability_policy_generated.pl
#   perl scripts/jawncode_emit_registry.pl --policy-module-check
our @CAPABILITY_POLICY_GENERATED = (
	{
		'answers' => [
			'fill in this form for me',
			'press the save button',
			'what is in the name field?',
		],
		'confirm' => 1,
		'cost' => 'fast',
		'desc' => 'work with the window the person attached you to: read a field, fill fields, or press a button; fill and press wait for confirmation, read does not',
		'function' => 'page',
		'kind' => 'write',
		'name' => 'page',
		'params' => {
			'do' => 'read a field, or fill and press (fill and press change the screen)',
			'fields' => 'for fill: a list of { field => "key", value => "text" } from PAGE ON SCREEN',
			'target' => 'for press: the button key from PAGE ON SCREEN',
		},
		'returns' => 'the named field values for read, or the acknowledgement of the fields set or the button pressed',
		'scope' => 'local',
		'source' => 'page',
		'tool' => 'page',
	},
	{
		'answers' => [
			'tell the table to play the album',
			'lock the phone',
			'on the tablet, open the calendar',
		],
		'confirm' => 1,
		'cost' => 'fast',
		'desc' => 'send a command to another of the person\'s machines, which runs it with its own guide; the peer must grant the Trusted rung',
		'function' => 'remote_command_send',
		'kind' => 'write',
		'method' => 'post',
		'name' => 'remote_control',
		'params' => {
			'args' => 'the verb\'s JSON arguments',
			'machine' => 'the peer in the person\'s words ("the table", "the phone") when the uuid is unknown',
			'remote_uuid' => 'the peer machine uuid',
			'text' => 'the request in the person\'s words',
			'verb' => 'a structured Guide verb instead of text',
		},
		'permission' => 'Trusted',
		'returns' => 'the peer\'s JSON result; that machine\'s own guide ran the request there',
		'route' => '/manager/remote_command/send',
		'scope' => 'peer',
		'source' => 'remote_control',
	},
	{
		'answers' => [
			'what is the price on this page?',
			'read the total from this site',
		],
		'confirm' => 0,
		'cost' => 'batch',
		'desc' => 'extract one value from a page this machine has fetched',
		'function' => 'web_measure_extract',
		'kind' => 'read',
		'name' => 'web_measure_extract',
		'params' => {
			'ctx' => 'the fetched page: { format, json, dom, raw }',
			'spec' => 'the measure spec (path, selector, row/match/within/count, attribute, number)',
		},
		'returns' => 'one value read from the page, with used and error',
		'scope' => 'local',
		'source' => 'web_measure',
	},
	{
		'answers' => [
			'measure the value next to this label',
			'suggest a measure for the total',
		],
		'confirm' => 0,
		'cost' => 'batch',
		'desc' => 'suggest working measure specs for a label on a page this machine has fetched',
		'function' => 'web_measure_suggest',
		'kind' => 'read',
		'name' => 'web_measure_suggest',
		'params' => {
			'ctx' => 'the fetched page: { format, json, dom, raw }',
			'label' => 'the label to look for on the page',
		},
		'returns' => 'candidate specs for the label, each with the value it reads',
		'scope' => 'local',
		'source' => 'web_measure',
	},
	{
		'answers' => [
			'measure the value I clicked',
			'set up a measure for this page',
		],
		'confirm' => 0,
		'cost' => 'batch',
		'desc' => 'offer the measure specs that really read the clicked value on this page',
		'function' => 'web_measure_candidates',
		'kind' => 'read',
		'method' => 'post',
		'name' => 'web_measure_candidates',
		'params' => {
			'dom' => 'the parsed page',
			'index' => 'which match of the selector was clicked',
			'json' => 'the decoded JSON document when the page is JSON',
			'selector' => 'the clicked element\'s CSS selector',
		},
		'returns' => 'candidate specs with the value each one reads, each tested against the page',
		'route' => '/manager/web/measure/set',
		'scope' => 'local',
		'source' => 'web_measure',
	},
);

1;
