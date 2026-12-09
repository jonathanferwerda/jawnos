// --- spreadsheet formula engine: parse, evaluate and recalculate. ----------
// This part is deliberately host-free at load: it only declares functions and
// small constants, so a bare vm context can load it on its own. The sheet
// model is {schema, sheets:[{name, rows:[[cell]]}]}.
// Plain cells are strings. Formula cells are {f:'=...', v:<typed JSON>} where
// v is number | boolean | string; v='' means not-yet-calculated.
//
// Internal typed values are tagged objects ({kind:'number'|'text'|'bool'|
// 'empty'|'error'|'range'}); they never leak into the stored model. A stored
// plain string "3" reads back as *text*, not a number: arithmetic coerces it,
// a range aggregate ignores it. An uncalculated formula cell (v='') reads as
// empty, so by context it is 0 for numbers and '' for text (and it counts for
// COUNTA, which inspects the raw cell). That is the one place the stored model
// cannot distinguish empty from a genuinely empty-string result.
// Budgets: a formula longer than 2048 chars evaluates to #VALUE!; AST depth
// over 64 is a parse #VALUE!; one recalc pass stops after 2,000,000 steps and
// cells not yet reached keep their old v. There is no dynamic code execution.

var officeFormulaErrorValues = {
	'#DIV/0!': true,
	'#VALUE!': true,
	'#REF!': true,
	'#NAME?': true,
	'#N/A': true,
	'#NUM!': true,
	'#CYCLE!': true
};
var officeFormulaBudgetAbort = { officeFormulaBudgetAbort: true };
var officeFormulaEmptyTyped = { kind: 'empty' };
var officeFormulaMaxSteps = 2000000;

function officeFormulaIsFormula(cell) {
	return !!(cell && typeof cell === 'object' && !Array.isArray(cell) &&
		typeof cell.f === 'string' && cell.f.charAt(0) === '=');
}

function officeFormulaEditorText(cell) {
	if (officeFormulaIsFormula(cell)) { return cell.f; }
	if (cell === null || cell === undefined || Array.isArray(cell)) { return ''; }
	if (typeof cell === 'string') { return cell; }
	if (typeof cell === 'boolean') { return cell ? 'TRUE' : 'FALSE'; }
	if (typeof cell === 'number') { return String(cell); }
	if (typeof cell === 'object' && ('v' in cell)) {
		var v = cell.v;
		if (typeof v === 'boolean') { return v ? 'TRUE' : 'FALSE'; }
		if (v === null || v === undefined) { return ''; }
		return String(v);
	}
	return '';
}

function officeFormulaDisplayNumber(value) {
	if (typeof value !== 'number') { return ''; }
	if (value === 0) { return '0'; }
	if (!isFinite(value)) { return String(value); }
	if (Math.floor(value) === value) { return String(value); }
	return String(parseFloat(value.toPrecision(12)));
}

function officeFormulaDisplayValue(v) {
	if (typeof v === 'boolean') { return v ? 'TRUE' : 'FALSE'; }
	if (typeof v === 'number') { return officeFormulaDisplayNumber(v); }
	if (typeof v === 'string') { return v; }
	return '';
}

function officeFormulaCellText(cell) {
	if (officeFormulaIsFormula(cell)) {
		if (!('v' in cell)) { return ''; }
		return officeFormulaDisplayValue(cell.v);
	}
	if (cell === null || cell === undefined || Array.isArray(cell)) { return ''; }
	if (typeof cell === 'string') { return cell; }
	if (typeof cell === 'boolean') { return cell ? 'TRUE' : 'FALSE'; }
	if (typeof cell === 'number') { return officeFormulaDisplayNumber(cell); }
	if (typeof cell === 'object' && ('v' in cell)) { return officeFormulaDisplayValue(cell.v); }
	return '';
}

function officeFormulaCellFromText(text, oldCell) {
	if (text === null || text === undefined) { return ''; }
	if (typeof text !== 'string') { text = String(text); }
	if (text === '' || text === '=') { return text; }
	if (text.charAt(0) === '=') {
		var v = '';
		if (officeFormulaIsFormula(oldCell) && oldCell.f === text && ('v' in oldCell)) { v = oldCell.v; }
		return { f: text, v: v };
	}
	return text;
}

function officeFormulaParse(f) {
	try {
		if (typeof f !== 'string' || f.charAt(0) !== '=') { return { error: '#VALUE!' }; }
		var parsed = officeFormulaParseInternal(f);
		// A bare unknown name is a #NAME? at parse time. Unknown *calls* are
		// left in the AST: the evaluator yields #NAME? for them (see below).
		if (parsed && parsed.ast && officeFormulaAstHasBareName(parsed.ast)) { return { error: '#NAME?' }; }
		return parsed;
	} catch (e) {
		return { error: '#VALUE!' };
	}
}

// ---------------------------------------------------------------- parser ---

function officeFormulaColumnIndex(letters) {
	var n = 0;
	var up = String(letters).toUpperCase();
	for (var i = 0; i < up.length; i++) {
		n = n * 26 + (up.charCodeAt(i) - 64);
	}
	return n - 1;
}

function officeFormulaAstChildren(node) {
	if (!node || typeof node !== 'object') { return []; }
	if (node.type === 'binary') { return [node.left, node.right]; }
	if (node.type === 'unary' || node.type === 'postfix') { return [node.arg]; }
	if (node.type === 'call') { return node.args || []; }
	return [];
}

function officeFormulaAstDepth(root) {
	var stack = [[root, 1]];
	var max = 0;
	while (stack.length) {
		var item = stack.pop();
		if (item[1] > max) { max = item[1]; }
		var kids = officeFormulaAstChildren(item[0]);
		for (var i = 0; i < kids.length; i++) {
			if (kids[i]) { stack.push([kids[i], item[1] + 1]); }
		}
	}
	return max;
}

function officeFormulaAstHasBareName(root) {
	var stack = [root];
	while (stack.length) {
		var node = stack.pop();
		if (!node || typeof node !== 'object') { continue; }
		if (node.type === 'name') { return true; }
		var kids = officeFormulaAstChildren(node);
		for (var i = 0; i < kids.length; i++) { stack.push(kids[i]); }
	}
	return false;
}

function officeFormulaParseInternal(f) {
	var s = String(f).slice(1);
	var pos = 0;
	var len = s.length;
	var depth = 0;

	function fail() { throw { officeFormulaParseFailed: true }; }
	function isWs(ch) { return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r'; }
	function skipWs() { while (pos < len && isWs(s.charAt(pos))) { pos++; } }
	function enterDepth() { depth++; if (depth > 64) { fail(); } }
	function exitDepth() { depth--; }
	function makeErrorNode(value, raw) { return { type: 'error', value: value, ref: raw }; }

	function parseQuotedSheetName() {
		pos++;
		var name = '';
		while (pos < len) {
			var ch = s.charAt(pos);
			if (ch === "'") {
				if (pos + 1 < len && s.charAt(pos + 1) === "'") { name += "'"; pos += 2; }
				else { pos++; return name; }
			}
			else { name += ch; pos++; }
		}
		fail();
		return name;
	}

	function tryParseSheetToken() {
		if (pos >= len) { return null; }
		if (s.charAt(pos) === "'") { return parseQuotedSheetName(); }
		var m = /^[A-Za-z0-9_][A-Za-z0-9_.$]*/.exec(s.slice(pos));
		if (!m) { return null; }
		pos += m[0].length;
		return m[0];
	}

	function parseCellEndpoint() {
		var m = /^(\$?)([A-Za-z]+)(\$?)(\d+)/.exec(s.slice(pos));
		if (!m) { return null; }
		pos += m[0].length;
		return { raw: m[0], col: officeFormulaColumnIndex(m[2]), row: parseInt(m[4], 10) };
	}

	function finishRefOrRange(sheet, first, start) {
		skipWs();
		if (pos >= len || s.charAt(pos) !== ':') {
			if (first.row === 0) { return makeErrorNode('#REF!', s.slice(start, pos)); }
			return { type: 'ref', sheet: sheet, col: first.col, row: first.row - 1, ref: first.raw };
		}
		pos++;
		skipWs();
		var second = parseCellEndpoint();
		if (!second) { fail(); }
		if (first.row === 0 || second.row === 0) { return makeErrorNode('#REF!', s.slice(start, pos)); }
		return {
			type: 'range', sheet: sheet,
			r1: Math.min(first.row - 1, second.row - 1), r2: Math.max(first.row - 1, second.row - 1),
			c1: Math.min(first.col, second.col), c2: Math.max(first.col, second.col),
			ref: first.raw + ':' + second.raw
		};
	}

	function parseSheetEndpoint(sheet) {
		skipWs();
		var mRow = /^\$?\d+\s*:\s*\$?\d+/.exec(s.slice(pos));
		if (mRow) { pos += mRow[0].length; return makeErrorNode('#REF!', sheet + '!' + mRow[0]); }
		var mCol = /^\$?[A-Za-z]+\s*:\s*\$?[A-Za-z]+(?![A-Za-z0-9])/.exec(s.slice(pos));
		if (mCol) { pos += mCol[0].length; return makeErrorNode('#REF!', sheet + '!' + mCol[0]); }
		var first = parseCellEndpoint();
		if (!first) { fail(); }
		return finishRefOrRange(sheet, first, pos - first.raw.length);
	}

	// Sheet prefix or 3-D prefix, by lookahead with restore. Returns null when
	// the token at pos is not followed by '!' (or a 3-D ':' sheet '!' tail), so
	// plain cell refs, calls and bare names fall through to the word parser.
	function tryParseSheetPrefix() {
		var start = pos;
		var first = tryParseSheetToken();
		if (first === null) { pos = start; return null; }
		skipWs();
		var ch = pos < len ? s.charAt(pos) : '';
		if (ch === '!') {
			pos++;
			return { sheet: first, threeD: false, start: start };
		}
		if (ch === ':') {
			pos++;
			skipWs();
			var second = tryParseSheetToken();
			if (second !== null) {
				skipWs();
				if (pos < len && s.charAt(pos) === '!') {
					pos++;
					parseSheetEndpoint(second);
					return { sheet: first, threeD: true, start: start };
				}
			}
		}
		pos = start;
		return null;
	}

	function parseNumberLiteral() {
		var m = /^(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?/.exec(s.slice(pos));
		if (!m) { fail(); }
		pos += m[0].length;
		return { type: 'number', value: parseFloat(m[0]) };
	}

	function parseStringLiteral() {
		pos++;
		var out = '';
		while (pos < len) {
			var ch = s.charAt(pos);
			if (ch === '"') {
				if (pos + 1 < len && s.charAt(pos + 1) === '"') { out += '"'; pos += 2; }
				else { pos++; return { type: 'string', value: out }; }
			}
			else { out += ch; pos++; }
		}
		fail();
		return { type: 'string', value: out };
	}

	function parseFunctionCall(rawName) {
		skipWs();
		if (pos >= len || s.charAt(pos) !== '(') { fail(); }
		pos++;
		var args = [];
		skipWs();
		if (pos < len && s.charAt(pos) === ')') {
			pos++;
			return { type: 'call', name: rawName.toUpperCase(), args: args };
		}
		while (true) {
			args.push(parseComparison());
			skipWs();
			if (pos < len && s.charAt(pos) === ',') { pos++; continue; }
			if (pos < len && s.charAt(pos) === ')') { pos++; break; }
			fail();
		}
		return { type: 'call', name: rawName.toUpperCase(), args: args };
	}

	function parseWordOrNumber() {
		skipWs();
		var start = pos;
		if (pos >= len) { fail(); }
		var prefix = tryParseSheetPrefix();
		if (prefix) {
			if (prefix.threeD) { return makeErrorNode('#REF!', s.slice(prefix.start, pos)); }
			return parseSheetEndpoint(prefix.sheet);
		}
		pos = start;
		skipWs();
		var ch = s.charAt(pos);
		var mRow = /^\$?\d+\s*:\s*\$?\d+/.exec(s.slice(pos));
		if (mRow) { pos += mRow[0].length; return makeErrorNode('#REF!', mRow[0]); }
		var isDigit = ch >= '0' && ch <= '9';
		if (isDigit || (ch === '.' && pos + 1 < len && s.charAt(pos + 1) >= '0' && s.charAt(pos + 1) <= '9')) {
			return parseNumberLiteral();
		}
		if (ch === '.') { fail(); }
		var mCol = /^\$?[A-Za-z]+\s*:\s*\$?[A-Za-z]+(?![A-Za-z0-9])/.exec(s.slice(pos));
		if (mCol) { pos += mCol[0].length; return makeErrorNode('#REF!', mCol[0]); }
		var identMatch = /^[A-Za-z_][A-Za-z0-9_.]*/.exec(s.slice(pos));
		if (identMatch) {
			var afterIdent = pos + identMatch[0].length;
			var look = afterIdent;
			while (look < len && isWs(s.charAt(look))) { look++; }
			if (look < len && s.charAt(look) === '(') {
				pos = afterIdent;
				return parseFunctionCall(identMatch[0]);
			}
		}
		var first = parseCellEndpoint();
		if (first) { return finishRefOrRange(null, first, start); }
		if (identMatch) {
			pos += identMatch[0].length;
			var upper = identMatch[0].toUpperCase();
			if (upper === 'TRUE') { return { type: 'bool', value: true }; }
			if (upper === 'FALSE') { return { type: 'bool', value: false }; }
			return { type: 'name', name: upper };
		}
		fail();
		return null;
	}

	function parseAtom() {
		skipWs();
		if (pos >= len) { fail(); }
		var ch = s.charAt(pos);
		if (ch === '(') {
			pos++;
			var inside = parseComparison();
			skipWs();
			if (pos >= len || s.charAt(pos) !== ')') { fail(); }
			pos++;
			return inside;
		}
		if (ch === '"') { return parseStringLiteral(); }
		return parseWordOrNumber();
	}

	function parsePostfix() {
		var node = parseAtom();
		while (true) {
			skipWs();
			if (pos < len && s.charAt(pos) === '%') { pos++; node = { type: 'postfix', op: '%', arg: node }; }
			else { break; }
		}
		return node;
	}

	// Unary minus binds tighter than ^ in this grammar (the Excel quirk), so
	// =-2^2 is (-2)^2 = 4. parsePostfix sits under parseUnary, so % also binds
	// tighter than ^: =50%^2 is 0.25.
	function parseUnary() {
		skipWs();
		if (pos < len && s.charAt(pos) === '-') {
			enterDepth();
			try {
				pos++;
				var arg = parseUnary();
				return { type: 'unary', op: '-', arg: arg };
			} finally { exitDepth(); }
		}
		return parsePostfix();
	}

	function parsePower() {
		var left = parseUnary();
		while (true) {
			skipWs();
			if (pos < len && s.charAt(pos) === '^') {
				pos++;
				var right = parseUnary();
				left = { type: 'binary', op: '^', left: left, right: right };
			}
			else { break; }
		}
		return left;
	}

	function parseMulDiv() {
		var left = parsePower();
		while (true) {
			skipWs();
			if (pos < len && (s.charAt(pos) === '*' || s.charAt(pos) === '/')) {
				var op = s.charAt(pos);
				pos++;
				var right = parsePower();
				left = { type: 'binary', op: op, left: left, right: right };
			}
			else { break; }
		}
		return left;
	}

	function parseAddSub() {
		var left = parseMulDiv();
		while (true) {
			skipWs();
			if (pos < len && (s.charAt(pos) === '+' || s.charAt(pos) === '-')) {
				var op = s.charAt(pos);
				pos++;
				var right = parseMulDiv();
				left = { type: 'binary', op: op, left: left, right: right };
			}
			else { break; }
		}
		return left;
	}

	function parseConcat() {
		var left = parseAddSub();
		while (true) {
			skipWs();
			if (pos < len && s.charAt(pos) === '&') {
				pos++;
				var right = parseAddSub();
				left = { type: 'binary', op: '&', left: left, right: right };
			}
			else { break; }
		}
		return left;
	}

	function matchComparisonOperator(consumeIt) {
		skipWs();
		var two = s.slice(pos, pos + 2);
		var op = '';
		if (two === '<>' || two === '<=' || two === '>=') { op = two; }
		else if (pos < len && (s.charAt(pos) === '=' || s.charAt(pos) === '<' || s.charAt(pos) === '>')) { op = s.charAt(pos); }
		if (op && consumeIt) { pos += op.length; }
		return op;
	}

	function parseComparison() {
		enterDepth();
		try {
			var left = parseConcat();
			var op = matchComparisonOperator(true);
			if (!op) { return left; }
			var right = parseConcat();
			skipWs();
			if (matchComparisonOperator(false)) { fail(); }
			return { type: 'binary', op: op, left: left, right: right };
		} finally { exitDepth(); }
	}

	try {
		var ast = parseComparison();
		skipWs();
		if (pos !== len) { fail(); }
		if (officeFormulaAstDepth(ast) > 64) { return { error: '#VALUE!' }; }
		return { ast: ast };
	} catch (e) {
		return { error: '#VALUE!' };
	}
}

// ------------------------------------------------------------ typed values -

function officeFormulaNumberTyped(value) { return { kind: 'number', value: value }; }
function officeFormulaTextTyped(value) { return { kind: 'text', value: value }; }
function officeFormulaBoolTyped(value) { return { kind: 'bool', value: !!value }; }
function officeFormulaErrorTyped(value) { return { kind: 'error', value: value }; }

function officeFormulaStep(ctx) {
	ctx.steps++;
	if (ctx.steps > officeFormulaMaxSteps) { throw officeFormulaBudgetAbort; }
}

function officeFormulaScalarError(typed) {
	if (!typed) { return officeFormulaErrorTyped('#VALUE!'); }
	if (typed.kind === 'error') { return typed; }
	if (typed.kind === 'range') { return officeFormulaErrorTyped('#VALUE!'); }
	return null;
}

function officeFormulaFiniteNumber(value) {
	if (typeof value !== 'number' || isNaN(value) || !isFinite(value)) { return officeFormulaErrorTyped('#NUM!'); }
	return officeFormulaNumberTyped(value === 0 ? 0 : value);
}

function officeFormulaTypedFromStored(v, errorStringsAreErrors) {
	if (typeof v === 'number') { return isFinite(v) ? officeFormulaNumberTyped(v === 0 ? 0 : v) : officeFormulaErrorTyped('#NUM!'); }
	if (typeof v === 'boolean') { return officeFormulaBoolTyped(v); }
	if (typeof v === 'string') {
		if (v === '') { return officeFormulaEmptyTyped; }
		if (errorStringsAreErrors && officeFormulaErrorValues[v]) { return officeFormulaErrorTyped(v); }
		return officeFormulaTextTyped(v);
	}
	return officeFormulaEmptyTyped;
}

function officeFormulaTypedFromCell(cell) {
	if (officeFormulaIsFormula(cell)) { return officeFormulaTypedFromStored(cell.v, true); }
	if (cell === null || cell === undefined || Array.isArray(cell)) { return officeFormulaEmptyTyped; }
	if (typeof cell === 'string') { return cell === '' ? officeFormulaEmptyTyped : officeFormulaTextTyped(cell); }
	if (typeof cell === 'number') { return officeFormulaTypedFromStored(cell, false); }
	if (typeof cell === 'boolean') { return officeFormulaBoolTyped(cell); }
	if (typeof cell === 'object' && ('v' in cell)) { return officeFormulaTypedFromStored(cell.v, false); }
	return officeFormulaEmptyTyped;
}

function officeFormulaRawCell(ctx, sheetIdx, r, c) {
	if (sheetIdx < 0 || sheetIdx >= ctx.sheets.length || r < 0 || c < 0) { return undefined; }
	var sheet = ctx.sheets[sheetIdx];
	if (!sheet || !Array.isArray(sheet.rows)) { return undefined; }
	var row = sheet.rows[r];
	if (!Array.isArray(row)) { return undefined; }
	return row[c];
}

function officeFormulaReadCellTyped(ctx, sheetIdx, r, c) {
	return officeFormulaTypedFromCell(officeFormulaRawCell(ctx, sheetIdx, r, c));
}

function officeFormulaParseNumericText(text) {
	var out = { ok: false, value: 0, error: '#VALUE!' };
	if (typeof text !== 'string') { return out; }
	var s = text.replace(/^\s+|\s+$/g, '');
	if (!s) { return out; }
	var percent = false;
	if (s.charAt(s.length - 1) === '%') {
		percent = true;
		s = s.slice(0, -1).replace(/\s+$/, '');
	}
	if (!/^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?$/.test(s)) { return out; }
	var n = parseFloat(s);
	if (percent) { n = n / 100; }
	if (!isFinite(n)) { out.error = '#NUM!'; return out; }
	out.ok = true;
	out.value = n === 0 ? 0 : n;
	out.error = null;
	return out;
}

function officeFormulaToNumberValue(typed) {
	var err = officeFormulaScalarError(typed);
	if (err) { return err; }
	if (typed.kind === 'empty') { return officeFormulaNumberTyped(0); }
	if (typed.kind === 'number') { return isFinite(typed.value) ? typed : officeFormulaErrorTyped('#NUM!'); }
	if (typed.kind === 'bool') { return officeFormulaNumberTyped(typed.value ? 1 : 0); }
	if (typed.kind === 'text') {
		var parsed = officeFormulaParseNumericText(typed.value);
		if (!parsed.ok) { return officeFormulaErrorTyped(parsed.error || '#VALUE!'); }
		return officeFormulaNumberTyped(parsed.value);
	}
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaToTextValue(typed) {
	var err = officeFormulaScalarError(typed);
	if (err) { return err; }
	if (typed.kind === 'empty') { return officeFormulaTextTyped(''); }
	if (typed.kind === 'bool') { return officeFormulaTextTyped(typed.value ? 'TRUE' : 'FALSE'); }
	if (typed.kind === 'number') { return officeFormulaTextTyped(String(typed.value)); }
	if (typed.kind === 'text') { return typed; }
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaToLogicalValue(typed) {
	var err = officeFormulaScalarError(typed);
	if (err) { return err; }
	if (typed.kind === 'empty') { return officeFormulaBoolTyped(false); }
	if (typed.kind === 'bool') { return typed; }
	if (typed.kind === 'number') { return officeFormulaBoolTyped(typed.value !== 0); }
	if (typed.kind === 'text') {
		var t = typed.value.replace(/^\s+|\s+$/g, '');
		var up = t.toUpperCase();
		if (up === 'TRUE') { return officeFormulaBoolTyped(true); }
		if (up === 'FALSE') { return officeFormulaBoolTyped(false); }
		var parsed = officeFormulaParseNumericText(typed.value);
		if (parsed.ok) { return officeFormulaBoolTyped(parsed.value !== 0); }
		return officeFormulaErrorTyped(parsed.error || '#VALUE!');
	}
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaCompareNumbers(a, b) { return a < b ? -1 : (a > b ? 1 : 0); }

function officeFormulaCompareStrings(a, b) {
	var al = String(a).toLowerCase();
	var bl = String(b).toLowerCase();
	return al < bl ? -1 : (al > bl ? 1 : 0);
}

function officeFormulaKindRank(kind) {
	if (kind === 'number') { return 0; }
	if (kind === 'text') { return 1; }
	if (kind === 'bool') { return 2; }
	return 3;
}

function officeFormulaCompareValues(a, b) {
	if (a.kind === 'empty' && b.kind === 'empty') { return 0; }
	if (a.kind === 'empty') {
		if (b.kind === 'number') { a = officeFormulaNumberTyped(0); }
		else if (b.kind === 'text') { a = officeFormulaTextTyped(''); }
		else if (b.kind === 'bool') { a = officeFormulaBoolTyped(false); }
	}
	if (b.kind === 'empty') {
		if (a.kind === 'number') { b = officeFormulaNumberTyped(0); }
		else if (a.kind === 'text') { b = officeFormulaTextTyped(''); }
		else if (a.kind === 'bool') { b = officeFormulaBoolTyped(false); }
	}
	if (a.kind !== b.kind) {
		var ra = officeFormulaKindRank(a.kind);
		var rb = officeFormulaKindRank(b.kind);
		return ra < rb ? -1 : 1;
	}
	if (a.kind === 'number') { return officeFormulaCompareNumbers(a.value, b.value); }
	if (a.kind === 'bool') { return a.value === b.value ? 0 : (a.value ? 1 : -1); }
	if (a.kind === 'text') { return officeFormulaCompareStrings(a.value, b.value); }
	return 0;
}

function officeFormulaApplyComparison(op, cmp) {
	if (op === '=') { return cmp === 0; }
	if (op === '<>') { return cmp !== 0; }
	if (op === '<') { return cmp < 0; }
	if (op === '>') { return cmp > 0; }
	if (op === '<=') { return cmp <= 0; }
	if (op === '>=') { return cmp >= 0; }
	return false;
}

function officeFormulaPowerValues(a, b) {
	if (a === 0 && b === 0) { return officeFormulaErrorTyped('#NUM!'); }
	if (a < 0 && b !== Math.floor(b)) { return officeFormulaErrorTyped('#NUM!'); }
	return officeFormulaFiniteNumber(Math.pow(a, b));
}

function officeFormulaTruncInt(n) { return n < 0 ? Math.ceil(n) : Math.floor(n); }

function officeFormulaShiftDecimal(value, delta) {
	var parts = value.toExponential().split('e');
	return Number(parts[0] + 'e' + (parseInt(parts[1], 10) + delta));
}

function officeFormulaRoundHalfAway(x, digits) {
	if (x === 0 || !isFinite(x)) { return x; }
	if (digits > 308) { return x; }
	var sign = x < 0 ? -1 : 1;
	var abs = Math.abs(x);
	if (digits >= 0 && Math.floor(abs) === abs) { return x; }
	var shifted = officeFormulaShiftDecimal(abs, digits);
	if (!isFinite(shifted)) { return x; }
	var rounded = Math.floor(shifted + 0.5);
	if (rounded === 0) { return 0; }
	return sign * officeFormulaShiftDecimal(rounded, -digits);
}

// ------------------------------------------------------------- evaluation --

function officeFormulaMakeContext(model) {
	var sheetByName = Object.create ? Object.create(null) : {};
	var sheetByLower = Object.create ? Object.create(null) : {};
	var widths = [];
	for (var i = 0; i < model.sheets.length; i++) {
		var sheet = model.sheets[i];
		var name = sheet && sheet.name !== undefined && sheet.name !== null ? String(sheet.name) : '';
		if (!Object.prototype.hasOwnProperty.call(sheetByName, name)) { sheetByName[name] = i; }
		var lower = name.toLowerCase();
		if (!Object.prototype.hasOwnProperty.call(sheetByLower, lower)) { sheetByLower[lower] = i; }
		var width = 0;
		var rows = sheet && Array.isArray(sheet.rows) ? sheet.rows : [];
		for (var r = 0; r < rows.length; r++) {
			if (Array.isArray(rows[r])) { width = Math.max(width, rows[r].length); }
		}
		widths.push(width);
	}
	return {
		model: model, sheets: model.sheets, currentSheet: 0, steps: 0,
		sheetByName: sheetByName, sheetByLower: sheetByLower, widths: widths
	};
}

function officeFormulaResolveSheet(ctx, name, currentSheet) {
	if (name === null || name === undefined) { return currentSheet; }
	if (Object.prototype.hasOwnProperty.call(ctx.sheetByName, name)) { return ctx.sheetByName[name]; }
	var lower = String(name).toLowerCase();
	if (Object.prototype.hasOwnProperty.call(ctx.sheetByLower, lower)) { return ctx.sheetByLower[lower]; }
	return -1;
}

function officeFormulaStoredBounds(ctx, range) {
	var sheet = ctx.sheets[range.sheet];
	var rowCount = sheet && Array.isArray(sheet.rows) ? sheet.rows.length : 0;
	var colCount = range.sheet >= 0 && range.sheet < ctx.widths.length ? ctx.widths[range.sheet] : 0;
	return {
		r1: Math.max(0, range.r1), r2: Math.min(range.r2, rowCount - 1),
		c1: Math.max(0, range.c1), c2: Math.min(range.c2, colCount - 1)
	};
}

function officeFormulaEvalBinary(ctx, node) {
	var left = officeFormulaEvalNode(ctx, node.left);
	var right = officeFormulaEvalNode(ctx, node.right);
	var leftErr = officeFormulaScalarError(left);
	if (leftErr) { return leftErr; }
	var rightErr = officeFormulaScalarError(right);
	if (rightErr) { return rightErr; }
	if (node.op === '&') {
		var lt = officeFormulaToTextValue(left);
		var rt = officeFormulaToTextValue(right);
		return officeFormulaTextTyped(lt.value + rt.value);
	}
	if (node.op === '=' || node.op === '<>' || node.op === '<' || node.op === '>' || node.op === '<=' || node.op === '>=') {
		return officeFormulaBoolTyped(officeFormulaApplyComparison(node.op, officeFormulaCompareValues(left, right)));
	}
	var ln = officeFormulaToNumberValue(left);
	if (ln.kind === 'error') { return ln; }
	var rn = officeFormulaToNumberValue(right);
	if (rn.kind === 'error') { return rn; }
	if (node.op === '+') { return officeFormulaFiniteNumber(ln.value + rn.value); }
	if (node.op === '-') { return officeFormulaFiniteNumber(ln.value - rn.value); }
	if (node.op === '*') { return officeFormulaFiniteNumber(ln.value * rn.value); }
	if (node.op === '/') {
		if (rn.value === 0) { return officeFormulaErrorTyped('#DIV/0!'); }
		return officeFormulaFiniteNumber(ln.value / rn.value);
	}
	if (node.op === '^') { return officeFormulaPowerValues(ln.value, rn.value); }
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaEvalNode(ctx, node) {
	officeFormulaStep(ctx);
	if (!node || typeof node !== 'object') { return officeFormulaErrorTyped('#VALUE!'); }
	var i;
	var raw;
	var err;
	var num;
	var sheetIdx;
	if (node.type === 'number') {
		return isFinite(node.value) ? officeFormulaNumberTyped(node.value === 0 ? 0 : node.value) : officeFormulaErrorTyped('#NUM!');
	}
	if (node.type === 'string') { return officeFormulaTextTyped(typeof node.value === 'string' ? node.value : String(node.value)); }
	if (node.type === 'bool') { return officeFormulaBoolTyped(!!node.value); }
	if (node.type === 'name') { return officeFormulaErrorTyped('#NAME?'); }
	if (node.type === 'error') { return officeFormulaErrorTyped(node.value || '#REF!'); }
	if (node.type === 'ref') {
		sheetIdx = officeFormulaResolveSheet(ctx, node.sheet, ctx.currentSheet);
		if (sheetIdx < 0 || node.row < 0 || node.col < 0) { return officeFormulaErrorTyped('#REF!'); }
		return officeFormulaReadCellTyped(ctx, sheetIdx, node.row, node.col);
	}
	if (node.type === 'range') {
		sheetIdx = officeFormulaResolveSheet(ctx, node.sheet, ctx.currentSheet);
		if (sheetIdx < 0) { return officeFormulaErrorTyped('#REF!'); }
		return { kind: 'range', sheet: sheetIdx, r1: node.r1, r2: node.r2, c1: node.c1, c2: node.c2 };
	}
	if (node.type === 'unary') {
		raw = officeFormulaEvalNode(ctx, node.arg);
		err = officeFormulaScalarError(raw);
		if (err) { return err; }
		num = officeFormulaToNumberValue(raw);
		if (num.kind === 'error') { return num; }
		return officeFormulaFiniteNumber(-num.value);
	}
	if (node.type === 'postfix') {
		raw = officeFormulaEvalNode(ctx, node.arg);
		err = officeFormulaScalarError(raw);
		if (err) { return err; }
		num = officeFormulaToNumberValue(raw);
		if (num.kind === 'error') { return num; }
		return officeFormulaFiniteNumber(num.value / 100);
	}
	if (node.type === 'binary') { return officeFormulaEvalBinary(ctx, node); }
	if (node.type === 'call') { return officeFormulaEvalCall(ctx, node); }
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaEvalScalarArgs(ctx, argNodes) {
	var values = [];
	var firstError = null;
	for (var i = 0; i < argNodes.length; i++) {
		var typed = officeFormulaEvalNode(ctx, argNodes[i]);
		var err = officeFormulaScalarError(typed);
		if (err && !firstError) { firstError = err; }
		values.push(typed);
	}
	return { values: values, error: firstError };
}

function officeFormulaEvalNumberArgs(ctx, argNodes) {
	var swept = officeFormulaEvalScalarArgs(ctx, argNodes);
	if (swept.error) { return { error: swept.error, numbers: [], values: swept.values }; }
	var numbers = [];
	for (var i = 0; i < swept.values.length; i++) {
		var n = officeFormulaToNumberValue(swept.values[i]);
		if (n.kind === 'error') { return { error: n, numbers: numbers, values: swept.values }; }
		numbers.push(n.value);
	}
	return { error: null, numbers: numbers, values: swept.values };
}

function officeFormulaIsFormulaRef(ctx, node) {
	if (!node || node.type !== 'ref') { return false; }
	var sheetIdx = officeFormulaResolveSheet(ctx, node.sheet, ctx.currentSheet);
	if (sheetIdx < 0) { return false; }
	return officeFormulaIsFormula(officeFormulaRawCell(ctx, sheetIdx, node.row, node.col));
}

function officeFormulaEvalLogical(ctx, argNodes, isAnd) {
	if (!argNodes.length) { return officeFormulaErrorTyped('#VALUE!'); }
	var values = [];
	var firstError = null;
	for (var a = 0; a < argNodes.length; a++) {
		var typed = officeFormulaEvalNode(ctx, argNodes[a]);
		if (typed.kind === 'error') {
			if (!firstError) { firstError = typed; }
			continue;
		}
		if (typed.kind === 'range') {
			var bounds = officeFormulaStoredBounds(ctx, typed);
			var stopRange = false;
			for (var r = bounds.r1; r <= bounds.r2 && !stopRange; r++) {
				for (var c = bounds.c1; c <= bounds.c2; c++) {
					officeFormulaStep(ctx);
					var cellTyped = officeFormulaReadCellTyped(ctx, typed.sheet, r, c);
					if (cellTyped.kind === 'error') {
						if (!firstError) { firstError = cellTyped; }
						stopRange = true;
						break;
					}
					if (cellTyped.kind === 'bool') { values.push(cellTyped.value); }
					else if (cellTyped.kind === 'number') { values.push(cellTyped.value !== 0); }
				}
			}
			continue;
		}
		if (typed.kind === 'empty') { continue; }
		if (typed.kind === 'bool') { values.push(typed.value); continue; }
		if (typed.kind === 'number') { values.push(typed.value !== 0); continue; }
		if (typed.kind === 'text') {
			var logical = officeFormulaToLogicalValue(typed);
			if (logical.kind === 'error') { if (!firstError) { firstError = logical; } }
			else { values.push(logical.value); }
		}
	}
	if (firstError) { return firstError; }
	if (!values.length) { return officeFormulaErrorTyped('#VALUE!'); }
	var result = isAnd;
	for (var i = 0; i < values.length; i++) {
		if (isAnd) { result = result && values[i]; }
		else { result = result || values[i]; }
	}
	return officeFormulaBoolTyped(result);
}

function officeFormulaEvalAggregate(ctx, name, argNodes) {
	if (!argNodes.length) { return officeFormulaErrorTyped('#VALUE!'); }
	var isCounta = name === 'COUNTA';
	var isCount = name === 'COUNT';
	var sum = 0;
	var numberCount = 0;
	var countaCount = 0;
	var minValue = null;
	var maxValue = null;
	function includeNumber(v) {
		sum += v;
		numberCount++;
		if (minValue === null || v < minValue) { minValue = v; }
		if (maxValue === null || v > maxValue) { maxValue = v; }
	}
	for (var a = 0; a < argNodes.length; a++) {
		var argNode = argNodes[a];
		var typed = officeFormulaEvalNode(ctx, argNode);
		if (typed.kind === 'error') {
			if (isCounta) {
				if (argNode.type === 'range' || argNode.type === 'error') { return typed; }
				if (argNode.type === 'ref' && officeFormulaResolveSheet(ctx, argNode.sheet, ctx.currentSheet) < 0) { return typed; }
				countaCount++;
				continue;
			}
			return typed;
		}
		if (typed.kind === 'range') {
			var bounds = officeFormulaStoredBounds(ctx, typed);
			for (var r = bounds.r1; r <= bounds.r2; r++) {
				for (var c = bounds.c1; c <= bounds.c2; c++) {
					officeFormulaStep(ctx);
					var raw = officeFormulaRawCell(ctx, typed.sheet, r, c);
					if (isCounta) {
						if (officeFormulaIsFormula(raw)) { countaCount++; }
						else if (officeFormulaTypedFromCell(raw).kind !== 'empty') { countaCount++; }
						continue;
					}
					var cellTyped = officeFormulaTypedFromCell(raw);
					if (cellTyped.kind === 'error') {
						if (isCount) { continue; }
						return cellTyped;
					}
					if (cellTyped.kind === 'number') { includeNumber(cellTyped.value); }
				}
			}
			continue;
		}
		if (isCounta) {
			if (typed.kind === 'empty') {
				if (officeFormulaIsFormulaRef(ctx, argNode)) { countaCount++; }
			}
			else { countaCount++; }
			continue;
		}
		if (typed.kind === 'empty') { continue; }
		if (isCount) {
			if (officeFormulaToNumberValue(typed).kind === 'number') { numberCount++; }
			continue;
		}
		var directNumber = officeFormulaToNumberValue(typed);
		if (directNumber.kind === 'error') { return directNumber; }
		includeNumber(directNumber.value);
	}
	if (isCounta) { return officeFormulaFiniteNumber(countaCount); }
	if (isCount) { return officeFormulaFiniteNumber(numberCount); }
	if (name === 'SUM') { return officeFormulaFiniteNumber(sum); }
	if (name === 'AVERAGE') {
		if (!numberCount) { return officeFormulaErrorTyped('#DIV/0!'); }
		return officeFormulaFiniteNumber(sum / numberCount);
	}
	if (name === 'MIN') { return officeFormulaFiniteNumber(numberCount ? minValue : 0); }
	if (name === 'MAX') { return officeFormulaFiniteNumber(numberCount ? maxValue : 0); }
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaRangeArgValue(ctx, node) {
	if (node && node.type === 'ref') {
		var sheetIdx = officeFormulaResolveSheet(ctx, node.sheet, ctx.currentSheet);
		if (sheetIdx < 0 || node.row < 0 || node.col < 0) { return officeFormulaErrorTyped('#REF!'); }
		return { kind: 'range', sheet: sheetIdx, r1: node.row, r2: node.row, c1: node.col, c2: node.col };
	}
	var typed = officeFormulaEvalNode(ctx, node);
	if (typed.kind === 'range') { return typed; }
	if (typed.kind === 'error') { return typed; }
	return officeFormulaErrorTyped('#VALUE!');
}

function officeFormulaEvalCriteriaArg(ctx, node) {
	var typed = officeFormulaEvalNode(ctx, node);
	var err = officeFormulaScalarError(typed);
	if (err) { return err; }
	return typed;
}

function officeFormulaParseCriteria(typed) {
	if (typed.kind === 'number') { return { kind: 'number', op: '=', value: typed.value }; }
	if (typed.kind === 'bool') { return { kind: 'bool', op: '=', value: typed.value }; }
	var raw = typed.kind === 'empty' ? '' : String(typed.value);
	var s = raw.replace(/^\s+|\s+$/g, '');
	var op = '=';
	var rest = s;
	var two = s.slice(0, 2);
	if (two === '>=' || two === '<=' || two === '<>') { op = two; rest = s.slice(2); }
	else if (s.charAt(0) === '>' || s.charAt(0) === '<' || s.charAt(0) === '=') { op = s.charAt(0); rest = s.slice(1); }
	rest = rest.replace(/^\s+|\s+$/g, '');
	var parsed = { kind: 'string', op: op, rest: rest, restKind: 'text', numberValue: 0, boolValue: false };
	if (rest !== '') {
		var numeric = officeFormulaParseNumericText(rest);
		if (numeric.ok) {
			parsed.restKind = 'number';
			parsed.numberValue = numeric.value;
			return parsed;
		}
		var upper = rest.toUpperCase();
		if (upper === 'TRUE' || upper === 'FALSE') {
			parsed.restKind = 'bool';
			parsed.boolValue = upper === 'TRUE';
		}
	}
	return parsed;
}

function officeFormulaCriteriaText(cell) {
	if (cell.kind === 'empty') { return ''; }
	if (cell.kind === 'number') { return String(cell.value); }
	if (cell.kind === 'bool') { return cell.value ? 'TRUE' : 'FALSE'; }
	return String(cell.value);
}

function officeFormulaGlobMatch(text, pattern) {
	var s = String(text).toLowerCase();
	var p = String(pattern).toLowerCase();
	var tokens = [];
	for (var i = 0; i < p.length; i++) {
		var ch = p.charAt(i);
		if (ch === '~' && i + 1 < p.length && '*?~'.indexOf(p.charAt(i + 1)) >= 0) {
			tokens.push({ type: 'lit', ch: p.charAt(i + 1) });
			i++;
		}
		else if (ch === '*') { tokens.push({ type: 'star' }); }
		else if (ch === '?') { tokens.push({ type: 'any' }); }
		else { tokens.push({ type: 'lit', ch: ch }); }
	}
	var si = 0;
	var ti = 0;
	var starToken = -1;
	var starMatch = 0;
	while (si < s.length) {
		if (ti < tokens.length && tokens[ti].type === 'any') { si++; ti++; }
		else if (ti < tokens.length && tokens[ti].type === 'lit' && tokens[ti].ch === s.charAt(si)) { si++; ti++; }
		else if (ti < tokens.length && tokens[ti].type === 'star') { starToken = ti; starMatch = si; ti++; }
		else if (starToken !== -1) { ti = starToken + 1; starMatch++; si = starMatch; }
		else { return false; }
	}
	while (ti < tokens.length && tokens[ti].type === 'star') { ti++; }
	return ti === tokens.length;
}

function officeFormulaCriteriaMatch(cell, crit) {
	if (!cell || cell.kind === 'error') { return false; }
	if (crit.kind === 'number') { return cell.kind === 'number' && cell.value === crit.value; }
	if (crit.kind === 'bool') { return cell.kind === 'bool' && cell.value === crit.value; }
	if (crit.restKind === 'number') {
		if (cell.kind === 'number') { return officeFormulaApplyComparison(crit.op, officeFormulaCompareNumbers(cell.value, crit.numberValue)); }
		return crit.op === '<>';
	}
	if (crit.restKind === 'bool') {
		if (cell.kind === 'bool') { return officeFormulaApplyComparison(crit.op, officeFormulaCompareNumbers(cell.value ? 1 : 0, crit.boolValue ? 1 : 0)); }
		return crit.op === '<>';
	}
	var text = officeFormulaCriteriaText(cell);
	if (crit.op === '=') { return officeFormulaGlobMatch(text, crit.rest); }
	if (crit.op === '<>') { return !officeFormulaGlobMatch(text, crit.rest); }
	return officeFormulaApplyComparison(crit.op, officeFormulaCompareStrings(text, crit.rest));
}

function officeFormulaEvalSumif(ctx, argNodes) {
	if (argNodes.length !== 2 && argNodes.length !== 3) { return officeFormulaErrorTyped('#VALUE!'); }
	var critRange = officeFormulaRangeArgValue(ctx, argNodes[0]);
	if (critRange.kind === 'error') { return critRange; }
	var critTyped = officeFormulaEvalCriteriaArg(ctx, argNodes[1]);
	if (critTyped.kind === 'error') { return critTyped; }
	var crit = officeFormulaParseCriteria(critTyped);
	var sumRange = critRange;
	if (argNodes.length === 3) {
		sumRange = officeFormulaRangeArgValue(ctx, argNodes[2]);
		if (sumRange.kind === 'error') { return sumRange; }
	}
	var height = critRange.r2 - critRange.r1 + 1;
	var width = critRange.c2 - critRange.c1 + 1;
	var total = 0;
	for (var dr = 0; dr < height; dr++) {
		for (var dc = 0; dc < width; dc++) {
			officeFormulaStep(ctx);
			var critCell = officeFormulaReadCellTyped(ctx, critRange.sheet, critRange.r1 + dr, critRange.c1 + dc);
			if (critCell.kind === 'error') { continue; }
			if (!officeFormulaCriteriaMatch(critCell, crit)) { continue; }
			var sumCell = officeFormulaReadCellTyped(ctx, sumRange.sheet, sumRange.r1 + dr, sumRange.c1 + dc);
			if (sumCell.kind === 'error') { return sumCell; }
			if (sumCell.kind === 'number') {
				total += sumCell.value;
				if (!isFinite(total)) { return officeFormulaErrorTyped('#NUM!'); }
			}
		}
	}
	return officeFormulaFiniteNumber(total);
}

function officeFormulaEvalSumifs(ctx, argNodes) {
	if (argNodes.length < 3 || argNodes.length % 2 === 0) { return officeFormulaErrorTyped('#VALUE!'); }
	var sumRange = officeFormulaRangeArgValue(ctx, argNodes[0]);
	if (sumRange.kind === 'error') { return sumRange; }
	var pairs = [];
	for (var i = 1; i < argNodes.length; i += 2) {
		var critRange = officeFormulaRangeArgValue(ctx, argNodes[i]);
		if (critRange.kind === 'error') { return critRange; }
		var critTyped = officeFormulaEvalCriteriaArg(ctx, argNodes[i + 1]);
		if (critTyped.kind === 'error') { return critTyped; }
		pairs.push({
			range: critRange,
			height: critRange.r2 - critRange.r1 + 1,
			width: critRange.c2 - critRange.c1 + 1,
			criteria: officeFormulaParseCriteria(critTyped)
		});
	}
	var height = pairs[0].height;
	var width = pairs[0].width;
	var total = 0;
	for (var dr = 0; dr < height; dr++) {
		for (var dc = 0; dc < width; dc++) {
			officeFormulaStep(ctx);
			var matched = true;
			for (var p = 0; p < pairs.length; p++) {
				var pair = pairs[p];
				var critCell = officeFormulaEmptyTyped;
				if (dr < pair.height && dc < pair.width) {
					critCell = officeFormulaReadCellTyped(ctx, pair.range.sheet, pair.range.r1 + dr, pair.range.c1 + dc);
				}
				if (critCell.kind === 'error') { matched = false; break; }
				if (!officeFormulaCriteriaMatch(critCell, pair.criteria)) { matched = false; break; }
			}
			if (!matched) { continue; }
			var sumCell = officeFormulaReadCellTyped(ctx, sumRange.sheet, sumRange.r1 + dr, sumRange.c1 + dc);
			if (sumCell.kind === 'error') { return sumCell; }
			if (sumCell.kind === 'number') {
				total += sumCell.value;
				if (!isFinite(total)) { return officeFormulaErrorTyped('#NUM!'); }
			}
		}
	}
	return officeFormulaFiniteNumber(total);
}

function officeFormulaEvalCall(ctx, node) {
	var name = node.name;
	var args = node.args || [];
	var numArgs;
	var raw;
	var err;
	var logical;
	var branch;
	var digits;
	if (name === 'TRUE') { return args.length === 0 ? officeFormulaBoolTyped(true) : officeFormulaErrorTyped('#VALUE!'); }
	if (name === 'FALSE') { return args.length === 0 ? officeFormulaBoolTyped(false) : officeFormulaErrorTyped('#VALUE!'); }
	if (name === 'IF') {
		if (args.length < 2 || args.length > 3) { return officeFormulaErrorTyped('#VALUE!'); }
		raw = officeFormulaEvalNode(ctx, args[0]);
		err = officeFormulaScalarError(raw);
		if (err) { return err; }
		logical = officeFormulaToLogicalValue(raw);
		if (logical.kind === 'error') { return logical; }
		branch = logical.value ? args[1] : (args.length > 2 ? args[2] : null);
		if (!branch) { return officeFormulaBoolTyped(false); }
		raw = officeFormulaEvalNode(ctx, branch);
		err = officeFormulaScalarError(raw);
		if (err) { return err; }
		return raw;
	}
	if (name === 'AND') { return officeFormulaEvalLogical(ctx, args, true); }
	if (name === 'OR') { return officeFormulaEvalLogical(ctx, args, false); }
	if (name === 'NOT') {
		if (args.length !== 1) { return officeFormulaErrorTyped('#VALUE!'); }
		raw = officeFormulaEvalNode(ctx, args[0]);
		err = officeFormulaScalarError(raw);
		if (err) { return err; }
		logical = officeFormulaToLogicalValue(raw);
		if (logical.kind === 'error') { return logical; }
		return officeFormulaBoolTyped(!logical.value);
	}
	if (name === 'SUM' || name === 'AVERAGE' || name === 'MIN' || name === 'MAX' || name === 'COUNT' || name === 'COUNTA') {
		return officeFormulaEvalAggregate(ctx, name, args);
	}
	if (name === 'SUMIF') { return officeFormulaEvalSumif(ctx, args); }
	if (name === 'SUMIFS') { return officeFormulaEvalSumifs(ctx, args); }
	if (name === 'ABS') {
		if (args.length !== 1) { return officeFormulaErrorTyped('#VALUE!'); }
		numArgs = officeFormulaEvalNumberArgs(ctx, args);
		if (numArgs.error) { return numArgs.error; }
		return officeFormulaFiniteNumber(Math.abs(numArgs.numbers[0]));
	}
	if (name === 'INT') {
		if (args.length !== 1) { return officeFormulaErrorTyped('#VALUE!'); }
		numArgs = officeFormulaEvalNumberArgs(ctx, args);
		if (numArgs.error) { return numArgs.error; }
		return officeFormulaFiniteNumber(Math.floor(numArgs.numbers[0]));
	}
	if (name === 'SQRT') {
		if (args.length !== 1) { return officeFormulaErrorTyped('#VALUE!'); }
		numArgs = officeFormulaEvalNumberArgs(ctx, args);
		if (numArgs.error) { return numArgs.error; }
		if (numArgs.numbers[0] < 0) { return officeFormulaErrorTyped('#NUM!'); }
		return officeFormulaFiniteNumber(Math.sqrt(numArgs.numbers[0]));
	}
	if (name === 'MOD') {
		if (args.length !== 2) { return officeFormulaErrorTyped('#VALUE!'); }
		numArgs = officeFormulaEvalNumberArgs(ctx, args);
		if (numArgs.error) { return numArgs.error; }
		if (numArgs.numbers[1] === 0) { return officeFormulaErrorTyped('#DIV/0!'); }
		return officeFormulaFiniteNumber(numArgs.numbers[0] - numArgs.numbers[1] * Math.floor(numArgs.numbers[0] / numArgs.numbers[1]));
	}
	if (name === 'POWER') {
		if (args.length !== 2) { return officeFormulaErrorTyped('#VALUE!'); }
		numArgs = officeFormulaEvalNumberArgs(ctx, args);
		if (numArgs.error) { return numArgs.error; }
		return officeFormulaPowerValues(numArgs.numbers[0], numArgs.numbers[1]);
	}
	if (name === 'ROUND') {
		if (args.length < 1 || args.length > 2) { return officeFormulaErrorTyped('#VALUE!'); }
		numArgs = officeFormulaEvalNumberArgs(ctx, args);
		if (numArgs.error) { return numArgs.error; }
		digits = args.length > 1 ? officeFormulaTruncInt(numArgs.numbers[1]) : 0;
		return officeFormulaFiniteNumber(officeFormulaRoundHalfAway(numArgs.numbers[0], digits));
	}
	return officeFormulaErrorTyped('#NAME?');
}

// ----------------------------------------------------------------- recalc --

function officeFormulaCanonicalJson(value) {
	if (value === undefined) { return 'undefined'; }
	if (value === null) { return 'null'; }
	if (typeof value === 'number') {
		if (value === 0) { return '0'; }
		if (!isFinite(value)) { return 'null'; }
		return String(value);
	}
	if (typeof value === 'string') { return JSON.stringify(value); }
	if (typeof value === 'boolean') { return value ? 'true' : 'false'; }
	if (Array.isArray(value)) {
		var parts = [];
		for (var i = 0; i < value.length; i++) { parts.push(officeFormulaCanonicalJson(value[i])); }
		return '[' + parts.join(',') + ']';
	}
	if (typeof value === 'object') {
		var keys = Object.keys(value).sort();
		var objectParts = [];
		for (var k = 0; k < keys.length; k++) {
			objectParts.push(JSON.stringify(keys[k]) + ':' + officeFormulaCanonicalJson(value[keys[k]]));
		}
		return '{' + objectParts.join(',') + '}';
	}
	return JSON.stringify(String(value));
}

function officeFormulaCollectRefRects(ctx, root, currentSheet, rects) {
	var stack = [root];
	while (stack.length) {
		var node = stack.pop();
		if (!node || typeof node !== 'object') { continue; }
		if (node.type === 'ref') {
			var refSheet = officeFormulaResolveSheet(ctx, node.sheet, currentSheet);
			if (refSheet >= 0 && node.row >= 0 && node.col >= 0) {
				rects.push({ sheet: refSheet, r1: node.row, r2: node.row, c1: node.col, c2: node.col });
			}
		}
		else if (node.type === 'range') {
			var rangeSheet = officeFormulaResolveSheet(ctx, node.sheet, currentSheet);
			if (rangeSheet >= 0) {
				rects.push({ sheet: rangeSheet, r1: node.r1, r2: node.r2, c1: node.c1, c2: node.c2 });
			}
		}
		var kids = officeFormulaAstChildren(node);
		for (var i = 0; i < kids.length; i++) { stack.push(kids[i]); }
	}
}

function officeFormulaCollectFormulaCells(ctx) {
	var infos = [];
	var byCoord = {};
	var s;
	var r;
	var c;
	for (s = 0; s < ctx.sheets.length; s++) {
		var sheet = ctx.sheets[s];
		if (!sheet || !Array.isArray(sheet.rows)) { continue; }
		for (r = 0; r < sheet.rows.length; r++) {
			var row = sheet.rows[r];
			if (!Array.isArray(row)) { continue; }
			for (c = 0; c < row.length; c++) {
				var cell = row[c];
				if (!officeFormulaIsFormula(cell)) { continue; }
				var info = {
					id: infos.length, key: s + ',' + r + ',' + c, sheet: s, r: r, c: c,
					cell: cell, f: cell.f, ast: null, parseError: null,
					depRects: [], depIds: [], depSet: {}
				};
				var parsed = officeFormulaParseInternal(cell.f);
				if (parsed && parsed.ast) {
					info.ast = parsed.ast;
					if (officeFormulaAstHasBareName(info.ast)) { info.parseError = '#NAME?'; }
					officeFormulaCollectRefRects(ctx, info.ast, s, info.depRects);
				}
				else { info.parseError = parsed && parsed.error ? parsed.error : '#VALUE!'; }
				infos.push(info);
				byCoord[info.key] = info;
			}
		}
	}
	var bySheet = [];
	for (s = 0; s < ctx.sheets.length; s++) { bySheet.push([]); }
	var i;
	for (i = 0; i < infos.length; i++) { bySheet[infos[i].sheet].push(infos[i]); }
	var dependents = [];
	for (i = 0; i < infos.length; i++) { dependents.push([]); }
	for (i = 0; i < infos.length; i++) {
		var current = infos[i];
		for (var d = 0; d < current.depRects.length; d++) {
			var rect = current.depRects[d];
			var candidates = bySheet[rect.sheet] || [];
			for (var k = 0; k < candidates.length; k++) {
				var candidate = candidates[k];
				if (candidate.r >= rect.r1 && candidate.r <= rect.r2 && candidate.c >= rect.c1 && candidate.c <= rect.c2) {
					if (!current.depSet[candidate.id]) {
						current.depSet[candidate.id] = true;
						current.depIds.push(candidate.id);
						dependents[candidate.id].push(current.id);
					}
				}
			}
		}
	}
	return { infos: infos, byCoord: byCoord, dependents: dependents };
}

function officeFormulaCoordInt(value) {
	var n = Number(value);
	if (!isFinite(n)) { return -1; }
	return Math.floor(n);
}

function officeFormulaDirtySheetIndex(ctx, item) {
	if (!item || typeof item !== 'object') { return -1; }
	var sheet = item.sheet;
	if (typeof sheet === 'number') {
		var idx = Math.floor(sheet);
		return idx >= 0 && idx < ctx.sheets.length ? idx : -1;
	}
	if (typeof sheet === 'string') {
		var byName = officeFormulaResolveSheet(ctx, sheet, 0);
		if (byName >= 0) { return byName; }
		if (/^\d+$/.test(sheet)) {
			var n = parseInt(sheet, 10);
			if (n < ctx.sheets.length) { return n; }
		}
		return -1;
	}
	if (sheet === undefined || sheet === null) { return ctx.sheets.length ? 0 : -1; }
	return -1;
}

function officeFormulaSelectedCells(ctx, collected, opts) {
	var infos = collected.infos;
	var selected = [];
	for (var i = 0; i < infos.length; i++) { selected.push(false); }
	if (!opts || opts.full || !Array.isArray(opts.dirty)) {
		for (i = 0; i < infos.length; i++) { selected[i] = true; }
		return selected;
	}
	var dirtyCoords = [];
	var seen = {};
	for (i = 0; i < opts.dirty.length; i++) {
		var item = opts.dirty[i];
		var sheetIdx = officeFormulaDirtySheetIndex(ctx, item);
		var rr = officeFormulaCoordInt(item && item.r);
		var cc = officeFormulaCoordInt(item && item.c);
		if (sheetIdx < 0 || rr < 0 || cc < 0) { continue; }
		var key = sheetIdx + ',' + rr + ',' + cc;
		if (seen[key]) { continue; }
		seen[key] = true;
		dirtyCoords.push({ sheet: sheetIdx, r: rr, c: cc, key: key });
	}
	var queue = [];
	function markAffected(info) {
		if (info && !selected[info.id]) {
			selected[info.id] = true;
			queue.push(info.id);
		}
	}
	for (i = 0; i < dirtyCoords.length; i++) {
		var seed = collected.byCoord[dirtyCoords[i].key];
		if (seed) { markAffected(seed); }
	}
	for (i = 0; i < dirtyCoords.length; i++) {
		var dirty = dirtyCoords[i];
		for (var f = 0; f < infos.length; f++) {
			var info = infos[f];
			for (var d = 0; d < info.depRects.length; d++) {
				var rect = info.depRects[d];
				if (rect.sheet === dirty.sheet && dirty.r >= rect.r1 && dirty.r <= rect.r2 && dirty.c >= rect.c1 && dirty.c <= rect.c2) {
					markAffected(info);
					break;
				}
			}
		}
	}
	for (var q = 0; q < queue.length; q++) {
		var followers = collected.dependents[queue[q]] || [];
		for (var j = 0; j < followers.length; j++) { markAffected(infos[followers[j]]); }
	}
	return selected;
}

// Iterative Tarjan. Edges run dependent -> precedent, so components come out
// precedents-first, which is the order cells must be evaluated in.
function officeFormulaTarjanSccs(infos, selected) {
	var indices = [];
	var low = [];
	var onStack = [];
	var stack = [];
	var sccs = [];
	var counter = 0;
	for (var i = 0; i < infos.length; i++) { indices.push(undefined); low.push(0); onStack.push(false); }
	function pushFrame(id) {
		indices[id] = counter;
		low[id] = counter;
		counter++;
		stack.push(id);
		onStack[id] = true;
		return { id: id, child: 0 };
	}
	for (i = 0; i < infos.length; i++) {
		if (!selected[i] || indices[i] !== undefined) { continue; }
		var work = [pushFrame(i)];
		while (work.length) {
			var frame = work[work.length - 1];
			var v = frame.id;
			var deps = infos[v].depIds || [];
			if (frame.child < deps.length) {
				var w = deps[frame.child];
				frame.child++;
				if (!selected[w]) { continue; }
				if (indices[w] === undefined) { work.push(pushFrame(w)); }
				else if (onStack[w] && indices[w] < low[v]) { low[v] = indices[w]; }
			}
			else {
				work.pop();
				if (work.length) {
					var parent = work[work.length - 1].id;
					if (low[v] < low[parent]) { low[parent] = low[v]; }
				}
				if (low[v] === indices[v]) {
					var scc = [];
					while (true) {
						var popped = stack.pop();
						onStack[popped] = false;
						scc.push(popped);
						if (popped === v) { break; }
					}
					sccs.push(scc);
				}
			}
		}
	}
	return sccs;
}

function officeFormulaTypedToStored(typed) {
	if (!typed || typed.kind === 'range') { return '#VALUE!'; }
	if (typed.kind === 'empty') { return ''; }
	if (typed.kind === 'number') { return isFinite(typed.value) ? (typed.value === 0 ? 0 : typed.value) : '#NUM!'; }
	if (typed.kind === 'bool' || typed.kind === 'text') { return typed.value; }
	if (typed.kind === 'error') { return typed.value; }
	return '#VALUE!';
}

function officeFormulaEvaluateStoredCell(ctx, info) {
	if (typeof info.f === 'string' && info.f.length > 2048) { return '#VALUE!'; }
	if (info.parseError) { return info.parseError; }
	if (!info.ast) { return '#VALUE!'; }
	ctx.currentSheet = info.sheet;
	var typed = officeFormulaEvalNode(ctx, info.ast);
	return officeFormulaTypedToStored(typed);
}

function officeFormulaRecalc(model, opts) {
	var counts = { changed: 0, errors: 0, cycles: 0 };
	function assignCell(info, newValue) {
		var oldValue = info.cell ? info.cell.v : undefined;
		if (officeFormulaCanonicalJson(oldValue) !== officeFormulaCanonicalJson(newValue)) {
			info.cell.v = newValue;
			counts.changed++;
		}
		if (newValue === '#CYCLE!') { counts.cycles++; }
		else if (typeof newValue === 'string' && officeFormulaErrorValues[newValue]) { counts.errors++; }
	}
	try {
		if (!model || !Array.isArray(model.sheets)) { return counts; }
		var ctx = officeFormulaMakeContext(model);
		var collected = officeFormulaCollectFormulaCells(ctx);
		var selected = officeFormulaSelectedCells(ctx, collected, opts || null);
		var sccs = officeFormulaTarjanSccs(collected.infos, selected);
		var aborted = false;
		for (var s = 0; s < sccs.length && !aborted; s++) {
			var scc = sccs[s];
			var cyclic = scc.length > 1;
			if (!cyclic && scc.length === 1) {
				var only = collected.infos[scc[0]];
				if (only && only.depSet && only.depSet[scc[0]]) { cyclic = true; }
			}
			if (cyclic) {
				for (var ci = 0; ci < scc.length; ci++) {
					var cycleInfo = collected.infos[scc[ci]];
					if (cycleInfo) { assignCell(cycleInfo, '#CYCLE!'); }
				}
				continue;
			}
			for (var n = 0; n < scc.length; n++) {
				var info = collected.infos[scc[n]];
				if (!info) { continue; }
				var newValue;
				try {
					newValue = officeFormulaEvaluateStoredCell(ctx, info);
				} catch (e) {
					if (e === officeFormulaBudgetAbort) { aborted = true; break; }
					newValue = '#VALUE!';
				}
				assignCell(info, newValue);
			}
		}
		return counts;
	} catch (e) {
		return counts;
	}
}
