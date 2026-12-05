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
			'press space to play',
			'open the menu',
		],
		'confirm' => 1,
		'cost' => 'fast',
		'desc' => 'work with the window the person attached you to or scoped you to: read/describe, press/click, key, fill/type, select, focus, hover or scroll; check the state with expect. Destructive controls are refused; a ctrl/alt/meta key needs confirmation; fill/type/select need page mode',
		'function' => 'page',
		'kind' => 'write',
		'name' => 'page',
		'params' => {
			'attr' => 'for read: the attribute to read from "target" to verify a state',
			'do' => 'read/describe, press/click, key, fill/type, select, focus, hover or scroll (press, key, fill, type, select and scroll change the screen)',
			'expect' => 'after an action: the state you expect to change, checked against the observation',
			'fields' => 'for fill/type: a list of { field => "key", value => "text" } from PAGE ON SCREEN',
			'key' => 'for key: the key to send, for the app\'s own shortcut',
			'mods' => 'for key: modifier keys, such as ctrl, alt, meta or shift',
			'scope' => 'for key: where the shortcut applies, such as app',
			'target' => 'for press/click, select, focus, hover or read: the control key or id from PAGE ON SCREEN or CONTROLS ON SCREEN',
		},
		'returns' => 'the named field values or attribute for read, or the acknowledgement of what was pressed, keyed, set or scrolled',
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
