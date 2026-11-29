#!/usr/bin/env node
// Exercise the screen-ratio step behind remote input
// (public/js/manager/remote_input/01_remote_control_iife.js).
//
// Only the pure function is evaluated: the file around it is an IIFE that binds
// handlers at load time. Output is one assertion per line and the exit status
// is the number of failures.

'use strict';

const fs = require('fs');
const vm = require('vm');

const source = fs.readFileSync(process.argv[2], 'utf8');
const match = source.match(/function screenScale\(target, source\) \{[\s\S]*?\n\t\}/);
if (!match) {
	console.log('not ok screenScale is found');
	process.exit(1);
}

const sandbox = {};
vm.createContext(sandbox);
vm.runInContext(match[0], sandbox);

let failures = 0;
function check(condition, name) {
	console.log((condition ? 'ok ' : 'not ok ') + name);
	if (!condition) { failures++; }
}
function near(a, b) { return Math.abs(a - b) < 0.0001; }

const small = sandbox.screenScale([1920, 1080], { width: 1280, height: 800 });
check(near(small.x, 1.5), 'a 1280-wide screen is stretched 1.5x into a 1920 target');
check(near(small.y, 1.35), 'and its height by the height ratio');

const big = sandbox.screenScale([1280, 720], { width: 1920, height: 1080 });
check(near(big.x, 2 / 3) && near(big.y, 2 / 3), 'a larger source is compressed into a smaller target');

const same = sandbox.screenScale([1366, 768], { width: 1366, height: 768 });
check(near(same.x, 1) && near(same.y, 1), 'equal screens keep a 1:1 step');

check(sandbox.screenScale(null, { width: 1280, height: 800 }).x === 1,
	'a headless target keeps the raw step');
check(sandbox.screenScale([1920, 1080], { width: 0, height: 0 }).x === 1,
	'an unknown source size keeps the raw step');
check(sandbox.screenScale([0, 0], { width: 1280, height: 800 }).x === 1,
	'an unknown target geometry keeps the raw step');

process.exit(failures);
