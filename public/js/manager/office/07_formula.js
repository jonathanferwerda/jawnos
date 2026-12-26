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

function officeFormulaCellText(cell, date1904) {
	if (cell && typeof cell === 'object' && !Array.isArray(cell) && typeof cell.fmt === 'string' && cell.fmt !== '') {
		if (typeof cell.v === 'string' && officeFormulaErrorValues[cell.v]) { return cell.v; }
		var typedV = (cell.v === null || cell.v === undefined) ? '' : cell.v;
		return officeFormulaFormatValue(typedV, cell.fmt, date1904 === true);
	}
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
	var oldStyle = null;
	if (oldCell && typeof oldCell === 'object' && !Array.isArray(oldCell) && oldCell.style && typeof oldCell.style === 'object' && !Array.isArray(oldCell.style)) {
		try { oldStyle = JSON.parse(JSON.stringify(oldCell.style)); }
		catch (e) { oldStyle = null; }
	}
	var hasOldStyle = !!(oldStyle && Object.keys(oldStyle).length);
	if (text === '') {
		if (hasOldStyle) { return { v: '', style: oldStyle }; }
		return '';
	}
	if (text === '=') { return text; }
	var oldFmt = (oldCell && typeof oldCell === 'object' && typeof oldCell.fmt === 'string' && oldCell.fmt !== '') ? oldCell.fmt : null;
	if (text.charAt(0) === '=') {
		var v = '';
		if (officeFormulaIsFormula(oldCell) && oldCell.f === text && ('v' in oldCell)) { v = oldCell.v; }
		var made = { f: text, v: v };
		if (oldFmt !== null) { made.fmt = oldFmt; }
		if (hasOldStyle) {
			try { made.style = JSON.parse(JSON.stringify(oldStyle)); }
			catch (e) { made.style = oldStyle; }
		}
		return made;
	}
	if (oldFmt !== null) {
		var formatted = { v: text, fmt: oldFmt };
		if (hasOldStyle) {
			try { formatted.style = JSON.parse(JSON.stringify(oldStyle)); }
			catch (e) { formatted.style = oldStyle; }
		}
		return formatted;
	}
	if (hasOldStyle) {
		var styled = { v: text };
		try { styled.style = JSON.parse(JSON.stringify(oldStyle)); }
		catch (e) { styled.style = oldStyle; }
		return styled;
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

function officeFormulaAstHasUnknownName(root, ctx, currentSheet) {
	var stack = [root];
	while (stack.length) {
		var node = stack.pop();
		if (!node || typeof node !== 'object') { continue; }
		if (node.type === 'name') {
			var resolveCtx = { currentSheet: currentSheet, sheetByName: ctx.sheetByName, sheetByLower: ctx.sheetByLower, names: ctx.names };
			if (!officeFormulaResolveName(resolveCtx, node)) { return true; }
		}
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

	// Variable atom ($app->setting, ${app}->setting or app->setting), by
	// lookahead with restore, mirroring tryParseSheetPrefix. The arrow is
	// the literal '->'; the captured names keep their original case. One
	// trailing ';' immediately after the setting is consumed and is not
	// part of the token. No match restores pos so $A$1 still parses as a
	// cell ref and a bare ident still parses as a call or name.
	function tryParseVariable() {
		var start = pos;
		var m = /^(?:(\$\{[^}&\n]+\})|(\$?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*))->([A-Za-z0-9_]+)/.exec(s.slice(pos));
		if (!m) { pos = start; return null; }
		pos += m[0].length;
		var token = m[0];
		if (pos < len && s.charAt(pos) === ';') { pos++; }
		var appRaw = m[1] ? m[1] : m[2];
		var app = appRaw;
		if (appRaw.slice(0, 2) === '${') { app = appRaw.slice(2, -1); }
		else if (appRaw.charAt(0) === '$') { app = appRaw.slice(1); }
		return { type: 'variable', token: token, app: app, setting: m[3] };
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
		var variableNode = tryParseVariable();
		if (variableNode) { return variableNode; }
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
	if (typed.kind === 'number') { return officeFormulaTextTyped(officeFormulaDisplayNumber(typed.value)); }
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

// ---------------------------------------------------- dates and formats --
// Pure proleptic Gregorian arithmetic (no Date objects here; the only Date
// use is the one clock snapshot in officeFormulaMakeContext). The 1900
// system keeps the Lotus leap-year bug: serial 60 is the fictitious
// 1900-02-29, dates from 1900-03-01 use epoch 1899-12-30, earlier dates
// use 1899-12-31. The 1904 system uses epoch 1904-01-01 (serial 0).

function officeFormulaFloorDiv(a, b) { return Math.floor(a / b); }

function officeFormulaDaysFromCivil(y, m, d) {
	var yy = y - (m <= 2 ? 1 : 0);
	var era = officeFormulaFloorDiv(yy, 400);
	var yoe = yy - era * 400;
	var mp = m > 2 ? m - 3 : m + 9;
	var doy = Math.floor((153 * mp + 2) / 5) + d - 1;
	var doe = yoe * 365 + Math.floor(yoe / 4) - Math.floor(yoe / 100) + doy;
	return era * 146097 + doe - 719468;
}

function officeFormulaCivilFromDays(z) {
	var zz = z + 719468;
	var era = officeFormulaFloorDiv(zz, 146097);
	var doe = zz - era * 146097;
	var yoe = Math.floor((doe - Math.floor(doe / 1460) + Math.floor(doe / 36524) - Math.floor(doe / 146096)) / 365);
	var y = yoe + era * 400;
	var doy = doe - (365 * yoe + Math.floor(yoe / 4) - Math.floor(yoe / 100));
	var mp = Math.floor((5 * doy + 2) / 153);
	var d = doy - Math.floor((153 * mp + 2) / 5) + 1;
	var m = mp + (mp < 10 ? 3 : -9);
	if (m <= 2) { y++; }
	return { y: y, m: m, d: d };
}

function officeFormulaSerialFirstOfMonth(y, m, date1904) {
	if (date1904 === true) {
		return officeFormulaDaysFromCivil(y, m, 1) - officeFormulaDaysFromCivil(1904, 1, 1);
	}
	if (y < 1900 || (y === 1900 && m <= 2)) {
		return officeFormulaDaysFromCivil(y, m, 1) - officeFormulaDaysFromCivil(1899, 12, 31);
	}
	return officeFormulaDaysFromCivil(y, m, 1) - officeFormulaDaysFromCivil(1899, 12, 30);
}

function officeFormulaSerialFromCivil(y, m, d, date1904) {
	var yy = officeFormulaTruncInt(Number(y));
	var mm = officeFormulaTruncInt(Number(m));
	var dd = officeFormulaTruncInt(Number(d));
	var monthOffset = officeFormulaFloorDiv(mm - 1, 12);
	var normY = yy + monthOffset;
	var normM = mm - monthOffset * 12;
	return officeFormulaSerialFirstOfMonth(normY, normM, date1904 === true) + (dd - 1);
}

function officeFormulaCivilFromSerial(serial, date1904) {
	var is1904 = date1904 === true;
	if (typeof serial !== 'number' || !isFinite(serial)) {
		return is1904 ? { y: 1904, m: 1, d: 0 } : { y: 1900, m: 1, d: 0 };
	}
	var s = Math.floor(serial);
	if (is1904) {
		if (s < 0) { return { y: 1904, m: 1, d: 0 }; }
		return officeFormulaCivilFromDays(officeFormulaDaysFromCivil(1904, 1, 1) + s);
	}
	if (s < 1) { return { y: 1900, m: 1, d: 0 }; }
	if (s === 60) { return { y: 1900, m: 2, d: 29 }; }
	if (s <= 59) { return officeFormulaCivilFromDays(officeFormulaDaysFromCivil(1899, 12, 31) + s); }
	return officeFormulaCivilFromDays(officeFormulaDaysFromCivil(1899, 12, 30) + s);
}

function officeFormulaFormatPresets() {
	return [
		{ name: 'General', fmt: '' },
		{ name: 'Number', fmt: '#,##0.00' },
		{ name: 'Integer', fmt: '#,##0' },
		{ name: 'Percent', fmt: '0.0%' },
		{ name: 'Currency', fmt: '$#,##0.00' },
		{ name: 'Date', fmt: 'yyyy-mm-dd' },
		{ name: 'Date & time', fmt: 'yyyy-mm-dd hh:mm' },
		{ name: 'Time', fmt: 'hh:mm' },
		{ name: 'Scientific', fmt: '0.00E+00' },
		{ name: 'Text', fmt: '@' }
	];
}

function officeFormulaPadNumber(value, width) {
	var s = String(value);
	while (s.length < width) { s = '0' + s; }
	return s;
}

function officeFormulaRenderTextFormat(text, fmt) {
	var out = '';
	var hasAt = false;
	for (var i = 0; i < fmt.length; i++) {
		var ch = fmt.charAt(i);
		if (ch === '"') {
			var endQuote = fmt.indexOf('"', i + 1);
			if (endQuote < 0) { return null; }
			out += fmt.slice(i + 1, endQuote);
			i = endQuote;
			continue;
		}
		if (ch === '\\') {
			if (i + 1 >= fmt.length) { return null; }
			out += fmt.charAt(i + 1);
			i++;
			continue;
		}
		if (ch === ';' || ch === '[' || ch === ']' || ch === '_' || ch === '*' || ch === '?') { return null; }
		if (ch === '@') { hasAt = true; out += text; continue; }
		out += ch;
	}
	return hasAt ? out : null;
}

function officeFormulaTokenizeFormat(fmt) {
	var tokens = [];
	var unquoted = '';
	var i = 0;
	while (i < fmt.length) {
		var ch = fmt.charAt(i);
		if (ch === '"') {
			var endQuote = fmt.indexOf('"', i + 1);
			if (endQuote < 0) { return null; }
			var litText = fmt.slice(i + 1, endQuote);
			if (litText) { tokens.push({ type: 'lit', text: litText }); }
			i = endQuote + 1;
			continue;
		}
		if (ch === '\\') {
			if (i + 1 >= fmt.length) { return null; }
			tokens.push({ type: 'lit', text: fmt.charAt(i + 1) });
			i += 2;
			continue;
		}
		if (ch === ';' || ch === '[' || ch === ']' || ch === '_' || ch === '*' || ch === '?') { return null; }
		var lower = ch.toLowerCase();
		if (lower === 'y' || lower === 'd' || lower === 'h' || lower === 'm' || lower === 's') {
			var runEnd = i + 1;
			while (runEnd < fmt.length && fmt.charAt(runEnd).toLowerCase() === lower) { runEnd++; }
			unquoted += fmt.slice(i, runEnd);
			tokens.push({ type: 'date', letter: lower, len: runEnd - i });
			i = runEnd;
			continue;
		}
		if (lower === 'e') {
			var signCh = i + 1 < fmt.length ? fmt.charAt(i + 1) : '';
			if (signCh === '+' || signCh === '-') {
				var zeroEnd = i + 2;
				while (zeroEnd < fmt.length && fmt.charAt(zeroEnd) === '0') { zeroEnd++; }
				if (zeroEnd > i + 2) {
					unquoted += fmt.slice(i, zeroEnd);
					tokens.push({ type: 'sci', sign: signCh, zeros: zeroEnd - (i + 2) });
					i = zeroEnd;
					continue;
				}
			}
			unquoted += ch;
			tokens.push({ type: 'lit', text: ch });
			i++;
			continue;
		}
		unquoted += ch;
		if (ch === '0' || ch === '#') { tokens.push({ type: 'digit', ch: ch }); }
		else if (ch === '.') { tokens.push({ type: 'dot' }); }
		else if (ch === ',') { tokens.push({ type: 'comma' }); }
		else if (ch === '%') { tokens.push({ type: 'percent' }); }
		else if (ch === '@') { tokens.push({ type: 'at' }); }
		else { tokens.push({ type: 'lit', text: ch }); }
		i++;
	}
	var rawLower = unquoted.toLowerCase();
	if (rawLower.indexOf('am/pm') >= 0 || rawLower.indexOf('a/p') >= 0) { return null; }
	var t;
	var j;
	for (t = 0; t < tokens.length; t++) {
		var tok = tokens[t];
		if (tok.type === 'date' && tok.letter !== 'y' && tok.len >= 3) { return null; }
	}
	for (t = 0; t < tokens.length; t++) {
		var mtok = tokens[t];
		if (mtok.type !== 'date' || mtok.letter !== 'm') { continue; }
		var prevLetter = null;
		for (j = t - 1; j >= 0; j--) {
			var prev = tokens[j];
			if (prev.type === 'lit' && prev.text === ':') { continue; }
			if (prev.type === 'date') { prevLetter = prev.letter; }
			break;
		}
		var nextLetter = null;
		for (j = t + 1; j < tokens.length; j++) {
			var next = tokens[j];
			if (next.type === 'lit' && next.text === ':') { continue; }
			if (next.type === 'date') { nextLetter = next.letter; }
			break;
		}
		mtok.minute = prevLetter === 'h' || nextLetter === 's';
	}
	return tokens;
}

function officeFormulaFormatPlainNumber(absValue, intPh, fracPh, grouping) {
	if (fracPh.length > 100) { return null; }
	var rounded = officeFormulaRoundHalfAway(absValue, fracPh.length);
	if (!isFinite(rounded) || rounded >= 1e21) { return null; }
	var fixed = rounded.toFixed(fracPh.length);
	var dotAt = fixed.indexOf('.');
	var intDigits = dotAt >= 0 ? fixed.slice(0, dotAt) : fixed;
	var fracDigits = dotAt >= 0 ? fixed.slice(dotAt + 1) : '';
	var fracEnd = fracDigits.length;
	while (fracEnd > 0 && fracPh.charAt(fracEnd - 1) === '#' && fracDigits.charAt(fracEnd - 1) === '0') { fracEnd--; }
	fracDigits = fracDigits.slice(0, fracEnd);
	var intRendered;
	if (Math.floor(rounded) === 0 && intPh.indexOf('0') < 0) {
		intRendered = '';
	}
	else {
		intRendered = intDigits;
		var need = 0;
		for (var k = 0; k < intPh.length; k++) {
			if (intPh.charAt(k) === '0') { need++; }
		}
		while (intRendered.length < need) { intRendered = '0' + intRendered; }
	}
	if (grouping && intRendered.length > 3) {
		var grouped = '';
		var rest = intRendered;
		while (rest.length > 3) {
			grouped = ',' + rest.slice(rest.length - 3) + grouped;
			rest = rest.slice(0, rest.length - 3);
		}
		intRendered = rest + grouped;
	}
	if (fracDigits) { return intRendered + '.' + fracDigits; }
	return intRendered;
}

function officeFormulaFormatDateNumber(value, tokens, date1904) {
	var is1904 = date1904 === true;
	var maxSerial = is1904 ? 2957003 : 2958465;
	if (!isFinite(value) || value < 0 || value > maxSerial) { return null; }
	var hasS = false;
	var hasMinute = false;
	var hasH = false;
	var i;
	var tok;
	for (i = 0; i < tokens.length; i++) {
		tok = tokens[i];
		if (tok.type !== 'date') { continue; }
		if (tok.letter === 's') { hasS = true; }
		else if (tok.letter === 'h') { hasH = true; }
		else if (tok.letter === 'm' && tok.minute) { hasMinute = true; }
	}
	var unit = hasS ? 1 : (hasMinute ? 60 : (hasH ? 3600 : 0));
	var daySerial;
	var secOfDay = 0;
	if (unit) {
		var factor = 86400 / unit;
		var roundedUnits = officeFormulaRoundHalfAway(value * factor, 0);
		var totalSec = Math.round(roundedUnits * unit);
		daySerial = Math.floor(totalSec / 86400);
		if (daySerial > maxSerial) { return null; }
		secOfDay = totalSec - daySerial * 86400;
	}
	else {
		daySerial = Math.floor(value);
	}
	var civil = officeFormulaCivilFromSerial(daySerial, is1904);
	var hour = Math.floor(secOfDay / 3600);
	var minute = Math.floor((secOfDay - hour * 3600) / 60);
	var second = secOfDay - hour * 3600 - minute * 60;
	var out = '';
	for (i = 0; i < tokens.length; i++) {
		tok = tokens[i];
		if (tok.type === 'lit') { out += tok.text; }
		else if (tok.type === 'dot') { out += '.'; }
		else if (tok.type === 'comma') { out += ','; }
		else if (tok.type === 'percent') { out += '%'; }
		else if (tok.type === 'date') {
			if (tok.letter === 'y') {
				out += tok.len <= 2 ? officeFormulaPadNumber(((civil.y % 100) + 100) % 100, 2) : officeFormulaPadNumber(civil.y, 4);
			}
			else if (tok.letter === 'd') {
				out += tok.len === 1 ? String(civil.d) : officeFormulaPadNumber(civil.d, 2);
			}
			else if (tok.letter === 'h') {
				out += tok.len === 1 ? String(hour) : officeFormulaPadNumber(hour, 2);
			}
			else if (tok.letter === 's') {
				out += tok.len === 1 ? String(second) : officeFormulaPadNumber(second, 2);
			}
			else if (tok.letter === 'm') {
				var mValue = tok.minute ? minute : civil.m;
				out += tok.len === 1 ? String(mValue) : officeFormulaPadNumber(mValue, 2);
			}
		}
		else { return null; }
	}
	return out;
}

function officeFormulaFormatNumericNumber(value, tokens) {
	var hasPercent = false;
	var hasDigit = false;
	var hasSciToken = false;
	var i;
	var tok;
	for (i = 0; i < tokens.length; i++) {
		tok = tokens[i];
		if (tok.type === 'percent') { hasPercent = true; }
		else if (tok.type === 'digit') { hasDigit = true; }
		else if (tok.type === 'sci') { hasSciToken = true; }
	}
	if (!hasDigit && !hasSciToken) {
		var litOut = '';
		for (i = 0; i < tokens.length; i++) {
			tok = tokens[i];
			if (tok.type === 'lit') { litOut += tok.text; }
			else if (tok.type === 'dot') { litOut += '.'; }
			else if (tok.type === 'comma') { litOut += ','; }
			else if (tok.type === 'percent') { litOut += '%'; }
			else { return null; }
		}
		return value < 0 ? '-' + litOut : litOut;
	}
	var firstCore = -1;
	var lastCore = -1;
	for (i = 0; i < tokens.length; i++) {
		tok = tokens[i];
		if (tok.type === 'digit' || tok.type === 'dot' || tok.type === 'comma' || tok.type === 'sci') {
			if (firstCore < 0) { firstCore = i; }
			lastCore = i;
		}
	}
	for (i = firstCore; i <= lastCore; i++) {
		tok = tokens[i];
		if (tok.type !== 'digit' && tok.type !== 'dot' && tok.type !== 'comma' && tok.type !== 'sci') { return null; }
	}
	var intPh = '';
	var fracPh = '';
	var seenDot = false;
	var dotCount = 0;
	var grouping = false;
	var sci = null;
	for (i = 0; i < tokens.length; i++) {
		tok = tokens[i];
		if (tok.type === 'digit') {
			if (sci) { return null; }
			if (seenDot) { fracPh += tok.ch; }
			else { intPh += tok.ch; }
		}
		else if (tok.type === 'dot') {
			if (sci) { return null; }
			dotCount++;
			if (dotCount > 1) { return null; }
			seenDot = true;
		}
		else if (tok.type === 'comma') {
			if (sci || seenDot) { return null; }
			var prev = i > 0 ? tokens[i - 1] : null;
			var next = i + 1 < tokens.length ? tokens[i + 1] : null;
			if (!prev || prev.type !== 'digit' || !next || next.type !== 'digit') { return null; }
			grouping = true;
		}
		else if (tok.type === 'sci') {
			if (sci) { return null; }
			sci = tok;
		}
	}
	var scaled = value * (hasPercent ? 100 : 1);
	if (!isFinite(scaled)) { return null; }
	var formatted = '';
	if (sci) {
		if (!intPh && !fracPh) { return null; }
		var absScaled = Math.abs(scaled);
		var exponent = 0;
		var mantissaStr = '';
		if (absScaled === 0) {
			mantissaStr = officeFormulaFormatPlainNumber(0, intPh, fracPh, grouping);
			if (mantissaStr === null) { return null; }
		}
		else {
			exponent = Math.floor(Math.log10(absScaled));
			var mantissa = absScaled / Math.pow(10, exponent);
			var guard = 0;
			while (mantissa >= 10 && guard < 10) { mantissa /= 10; exponent++; guard++; }
			while (mantissa < 1 && mantissa > 0 && guard < 20) { mantissa *= 10; exponent--; guard++; }
			var roundedMantissa = officeFormulaRoundHalfAway(mantissa, fracPh.length);
			if (roundedMantissa >= 10) {
				roundedMantissa = officeFormulaRoundHalfAway(roundedMantissa / 10, fracPh.length);
				exponent++;
			}
			mantissaStr = officeFormulaFormatPlainNumber(roundedMantissa, intPh, fracPh, grouping);
			if (mantissaStr === null) { return null; }
		}
		var expText = officeFormulaPadNumber(Math.abs(exponent), sci.zeros);
		var expSign = exponent < 0 ? '-' : (sci.sign === '+' ? '+' : '');
		formatted = mantissaStr + 'E' + expSign + expText;
	}
	else {
		if (Math.abs(scaled) >= 1e21) { return null; }
		formatted = officeFormulaFormatPlainNumber(Math.abs(scaled), intPh, fracPh, grouping);
		if (formatted === null) { return null; }
	}
	var out = '';
	var inserted = false;
	for (i = 0; i < tokens.length; i++) {
		tok = tokens[i];
		if (tok.type === 'digit' || tok.type === 'dot' || tok.type === 'comma' || tok.type === 'sci') {
			if (!inserted) { out += formatted; inserted = true; }
		}
		else if (tok.type === 'lit') { out += tok.text; }
		else if (tok.type === 'percent') { out += '%'; }
		else { return null; }
	}
	if (value < 0) { out = '-' + out; }
	return out;
}

function officeFormulaFormatValue(value, fmt, date1904) {
	if (typeof fmt !== 'string' || fmt === '' || fmt.toLowerCase() === 'general') {
		return officeFormulaDisplayValue(value);
	}
	if (typeof value === 'string' && officeFormulaErrorValues[value]) { return value; }
	if (typeof value === 'boolean') { return value ? 'TRUE' : 'FALSE'; }
	if (value === null || value === undefined || typeof value === 'string') {
		var text = (value === null || value === undefined) ? '' : value;
		var rendered = officeFormulaRenderTextFormat(text, fmt);
		return rendered === null ? text : rendered;
	}
	if (typeof value !== 'number') { return officeFormulaDisplayValue(value); }
	if (!isFinite(value)) { return officeFormulaDisplayValue(value); }
	var tokens = officeFormulaTokenizeFormat(fmt);
	if (!tokens) { return officeFormulaDisplayValue(value); }
	var hasDate = false;
	var hasDigit = false;
	var hasSci = false;
	var hasAt = false;
	for (var i = 0; i < tokens.length; i++) {
		var tok = tokens[i];
		if (tok.type === 'date') { hasDate = true; }
		else if (tok.type === 'digit') { hasDigit = true; }
		else if (tok.type === 'sci') { hasSci = true; }
		else if (tok.type === 'at') { hasAt = true; }
	}
	if (hasAt) { return officeFormulaDisplayValue(value); }
	if (hasDate && (hasDigit || hasSci)) { return officeFormulaDisplayValue(value); }
	if (hasDate) {
		var dateText = officeFormulaFormatDateNumber(value, tokens, date1904 === true);
		return dateText === null ? officeFormulaDisplayValue(value) : dateText;
	}
	var numText = officeFormulaFormatNumericNumber(value, tokens);
	return numText === null ? officeFormulaDisplayValue(value) : numText;
}

// ------------------------------------------------------------- evaluation --

// Normalized variable key: strip one trailing ';', strip a leading '$' or
// a leading '${...}' app segment, lowercase, then collapse whitespace runs
// to '_' and underscore runs to '_' (the unformat_name shape).
function officeFormulaNormalizeVariableKey(raw) {
	var s = (raw === null || raw === undefined) ? '' : String(raw);
	if (s.charAt(s.length - 1) === ';') { s = s.slice(0, -1); }
	if (s.slice(0, 2) === '${') {
		var closeAt = s.indexOf('}');
		if (closeAt >= 2) { s = s.slice(2, closeAt) + s.slice(closeAt + 1); }
		else { s = s.slice(2); }
	}
	else if (s.charAt(0) === '$') { s = s.slice(1); }
	s = s.toLowerCase();
	s = s.replace(/\s+/g, '_');
	s = s.replace(/_+/g, '_');
	return s;
}

function officeFormulaMakeContext(model, opts) {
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
	var date1904 = !!(model && model.date1904 === true);
	var todayCivil = null;
	var nowFrac = null;
	if (opts && opts.today && typeof opts.today === 'object' &&
		typeof opts.today.y === 'number' && isFinite(opts.today.y) &&
		typeof opts.today.m === 'number' && isFinite(opts.today.m) &&
		typeof opts.today.d === 'number' && isFinite(opts.today.d)) {
		todayCivil = {
			y: officeFormulaTruncInt(opts.today.y),
			m: officeFormulaTruncInt(opts.today.m),
			d: officeFormulaTruncInt(opts.today.d)
		};
	}
	if (opts && typeof opts.nowFrac === 'number' && isFinite(opts.nowFrac)) { nowFrac = opts.nowFrac; }
	if (!todayCivil || nowFrac === null) {
		var hostNow = null;
		try { if (typeof Date !== 'undefined') { hostNow = new Date(); } } catch (hostError) { hostNow = null; }
		if (hostNow && isFinite(hostNow.getTime())) {
			if (!todayCivil) {
				todayCivil = { y: hostNow.getFullYear(), m: hostNow.getMonth() + 1, d: hostNow.getDate() };
			}
			if (nowFrac === null) {
				var dayMs = ((hostNow.getHours() * 60 + hostNow.getMinutes()) * 60 + hostNow.getSeconds()) * 1000 + hostNow.getMilliseconds();
				nowFrac = dayMs / 86400000;
				if (!isFinite(nowFrac)) { nowFrac = 0; }
			}
		}
	}
	if (!todayCivil) { todayCivil = { y: date1904 ? 1904 : 1900, m: 1, d: 1 }; }
	if (nowFrac === null || !isFinite(nowFrac)) { nowFrac = 0; }
	var todaySerial = officeFormulaSerialFromCivil(todayCivil.y, todayCivil.m, todayCivil.d, date1904);
	var variables = Object.create ? Object.create(null) : {};
	if (opts && opts.variables && typeof opts.variables === 'object') {
		var variableKeys = Object.keys(opts.variables);
		for (var vi = 0; vi < variableKeys.length; vi++) {
			var variableRawValue = opts.variables[variableKeys[vi]];
			if (variableRawValue === null || variableRawValue === undefined) { continue; }
			variables[officeFormulaNormalizeVariableKey(variableKeys[vi])] = String(variableRawValue);
		}
	}
	return {
		model: model, sheets: model.sheets, currentSheet: 0, steps: 0,
		sheetByName: sheetByName, sheetByLower: sheetByLower, widths: widths,
		names: officeFormulaNamedRanges(model),
		date1904: date1904, today: todayCivil, todaySerial: todaySerial, nowFrac: nowFrac,
		variables: variables
	};
}

// Named ranges (docs/office-roadmap.md §4.3, §6.3): model.names maps an upper
// NAME to its sheet reference, such as 'Sheet1!$A$1:$B$2' or 'Sheet1!$B$1'.
// Resolved to a rect in the workbook context when a formula asks for it; an
// unparseable name is simply absent (so it stays #NAME? like an unknown name).
function officeFormulaNamedRanges(model) {
	var out = Object.create ? Object.create(null) : {};
	if (!model || !model.names || typeof model.names !== 'object' || Array.isArray(model.names)) { return out; }
	Object.keys(model.names).slice(0, 100).forEach(function(rawName) {
		var name = String(rawName).toUpperCase();
		if (!/^[A-Z_\\][A-Z0-9_.]{0,63}$/.test(name)) { return; }
		var ref = model.names[rawName];
		if (typeof ref !== 'string') { return; }
		ref = ref.replace(/^\s+|\s+$/g, '');
		if (ref.length > 1024) { return; }
		var sheet = null;
		var rest = ref;
		var bang = ref.lastIndexOf('!');
		if (bang >= 0) {
			var sheetPart = ref.slice(0, bang);
			rest = ref.slice(bang + 1);
			if (sheetPart.charAt(0) === "'" && sheetPart.charAt(sheetPart.length - 1) === "'") {
				sheetPart = sheetPart.slice(1, -1).replace(/''/g, "'");
			}
			if (!sheetPart) { return; }
			sheet = sheetPart;
		}
		var m1 = /^\$?([A-Za-z]+)\$?(\d+)$/.exec(rest);
		var m2 = /^\$?([A-Za-z]+)\$?(\d+)\s*:\s*\$?([A-Za-z]+)\$?(\d+)$/.exec(rest);
		var c1;
		var r1;
		var c2;
		var r2;
		if (m2) {
			c1 = officeFormulaColumnIndex(m2[1]);
			r1 = parseInt(m2[2], 10) - 1;
			c2 = officeFormulaColumnIndex(m2[3]);
			r2 = parseInt(m2[4], 10) - 1;
		}
		else if (m1) {
			c1 = officeFormulaColumnIndex(m1[1]);
			r1 = parseInt(m1[2], 10) - 1;
			c2 = c1;
			r2 = r1;
		}
		else { return; }
		if (!isFinite(r1) || !isFinite(r2) || c1 < 0 || c2 < 0 || r1 < 0 || r2 < 0) { return; }
		if (c1 > c2) { var tc = c1; c1 = c2; c2 = tc; }
		if (r1 > r2) { var tr = r1; r1 = r2; r2 = tr; }
		out[name] = { sheet: sheet, r1: r1, r2: r2, c1: c1, c2: c2 };
	});
	return out;
}

// A named range used as a formula operand: expanded to its sheet rect on the
// current sheet (or its own sheet when the name carries one). The AST node
// records the resolved rect and sheet so the evaluator, dependency collector
// and a second recalc pass all read the same place.
function officeFormulaResolveName(ctx, node) {
	if (!node || node.type !== 'name' || !ctx || !ctx.names) { return null; }
	var rect = ctx.names[node.name];
	if (!rect) { return null; }
	var sheet = rect.sheet === null || rect.sheet === undefined ? ctx.currentSheet : officeFormulaResolveSheet(ctx, rect.sheet, ctx.currentSheet);
	if (sheet < 0) { return null; }
	return { sheet: sheet, r1: rect.r1, r2: rect.r2, c1: rect.c1, c2: rect.c2 };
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
	if (node.type === 'variable') {
		var variableMap = ctx && ctx.variables && typeof ctx.variables === 'object' ? ctx.variables : {};
		var variableToken = typeof node.token === 'string' && node.token !== '' ? node.token :
			String(node.app || '') + '->' + String(node.setting || '');
		var variableKey = officeFormulaNormalizeVariableKey(variableToken);
		if (!Object.prototype.hasOwnProperty.call(variableMap, variableKey)) { return officeFormulaErrorTyped('#NAME?'); }
		var variableValue = variableMap[variableKey];
		if (variableValue === '') { return officeFormulaEmptyTyped; }
		return officeFormulaTextTyped(String(variableValue));
	}
	if (node.type === 'bool') { return officeFormulaBoolTyped(!!node.value); }
	if (node.type === 'name') {
		var named = officeFormulaResolveName(ctx, node);
		if (!named) { return officeFormulaErrorTyped('#NAME?'); }
		if (named.r1 === named.r2 && named.c1 === named.c2) {
			return officeFormulaReadCellTyped(ctx, named.sheet, named.r1, named.c1);
		}
		return { kind: 'range', sheet: named.sheet, r1: named.r1, r2: named.r2, c1: named.c1, c2: named.c2 };
	}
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

// Kind-strict lookup equality, deliberately unlike criteria matching: a
// number only equals a number, a bool only a bool, and text only matches
// text (case-insensitively, with * ? ~ wildcards from the lookup text).
// An empty candidate matches only an empty lookup and vice versa, so the
// text "1" never equals the number 1.
function officeFormulaLookupExactEqual(candidate, lookup) {
	if (!candidate || !lookup) { return false; }
	if (candidate.kind === 'error' || lookup.kind === 'error' || candidate.kind === 'range' || lookup.kind === 'range') { return false; }
	if (candidate.kind === 'empty' || lookup.kind === 'empty') {
		return candidate.kind === 'empty' && lookup.kind === 'empty';
	}
	if (candidate.kind !== lookup.kind) { return false; }
	if (candidate.kind === 'number') { return candidate.value === lookup.value; }
	if (candidate.kind === 'bool') { return !!candidate.value === !!lookup.value; }
	if (candidate.kind === 'text') { return officeFormulaGlobMatch(candidate.value, lookup.value); }
	return false;
}

// Ordering comparisons in approximate lookups only compare a candidate
// against a lookup of the same kind family; cross-kind candidates (and
// empty candidates always) are skipped.
function officeFormulaLookupComparable(candidate, lookup) {
	if (!candidate || !lookup) { return false; }
	if (candidate.kind === 'empty' || lookup.kind === 'empty') { return false; }
	if (candidate.kind !== lookup.kind) { return false; }
	return candidate.kind === 'number' || candidate.kind === 'text' || candidate.kind === 'bool';
}

function officeFormulaEvalLookupScalar(ctx, node) {
	var typed = officeFormulaEvalNode(ctx, node);
	var err = officeFormulaScalarError(typed);
	if (err) { return err; }
	return typed;
}

function officeFormulaEvalLookupIndex(ctx, node) {
	var typed = officeFormulaEvalNode(ctx, node);
	var num = officeFormulaToNumberValue(typed);
	if (num.kind === 'error') { return num; }
	return officeFormulaNumberTyped(officeFormulaTruncInt(num.value));
}

// Approximate search is a linear scan tracking the last row (in scan
// order) at or below the lookup, a documented deviation from Excel's
// binary search. An error candidate aborts the scan when encountered.
function officeFormulaEvalVlookup(ctx, argNodes) {
	if (argNodes.length < 2 || argNodes.length > 4) { return officeFormulaErrorTyped('#VALUE!'); }
	var lookup = officeFormulaEvalLookupScalar(ctx, argNodes[0]);
	if (lookup.kind === 'error') { return lookup; }
	var range = officeFormulaRangeArgValue(ctx, argNodes[1]);
	if (range.kind === 'error') { return range; }
	var height = range.r2 - range.r1 + 1;
	var width = range.c2 - range.c1 + 1;
	var colIndex = 1;
	if (argNodes.length > 2) {
		var colTyped = officeFormulaEvalLookupIndex(ctx, argNodes[2]);
		if (colTyped.kind === 'error') { return colTyped; }
		colIndex = colTyped.value;
	}
	if (colIndex < 1) { return officeFormulaErrorTyped('#VALUE!'); }
	if (colIndex > width) { return officeFormulaErrorTyped('#REF!'); }
	var approximate = true;
	if (argNodes.length > 3) {
		var rangeLookup = officeFormulaEvalLookupScalar(ctx, argNodes[3]);
		if (rangeLookup.kind === 'error') { return rangeLookup; }
		var logical = officeFormulaToLogicalValue(rangeLookup);
		if (logical.kind === 'error') { return logical; }
		approximate = logical.value;
	}
	var targetCol = range.c1 + colIndex - 1;
	var dr;
	var candidate;
	if (!approximate) {
		for (dr = 0; dr < height; dr++) {
			officeFormulaStep(ctx);
			candidate = officeFormulaReadCellTyped(ctx, range.sheet, range.r1 + dr, range.c1);
			if (candidate.kind === 'error') { return candidate; }
			if (officeFormulaLookupExactEqual(candidate, lookup)) {
				return officeFormulaReadCellTyped(ctx, range.sheet, range.r1 + dr, targetCol);
			}
		}
		return officeFormulaErrorTyped('#N/A');
	}
	var foundRow = -1;
	for (dr = 0; dr < height; dr++) {
		officeFormulaStep(ctx);
		candidate = officeFormulaReadCellTyped(ctx, range.sheet, range.r1 + dr, range.c1);
		if (candidate.kind === 'error') { return candidate; }
		if (officeFormulaLookupComparable(candidate, lookup) && officeFormulaCompareValues(candidate, lookup) <= 0) { foundRow = dr; }
	}
	if (foundRow < 0) { return officeFormulaErrorTyped('#N/A'); }
	return officeFormulaReadCellTyped(ctx, range.sheet, range.r1 + foundRow, targetCol);
}

function officeFormulaEvalIndex(ctx, argNodes) {
	if (argNodes.length !== 2 && argNodes.length !== 3) { return officeFormulaErrorTyped('#VALUE!'); }
	var range = officeFormulaRangeArgValue(ctx, argNodes[0]);
	if (range.kind === 'error') { return range; }
	var height = range.r2 - range.r1 + 1;
	var width = range.c2 - range.c1 + 1;
	var rowTyped = officeFormulaEvalLookupIndex(ctx, argNodes[1]);
	if (rowTyped.kind === 'error') { return rowTyped; }
	var rowArg = rowTyped.value;
	if (rowArg < 0) { return officeFormulaErrorTyped('#REF!'); }
	var row;
	var col;
	if (argNodes.length === 3) {
		var colTyped = officeFormulaEvalLookupIndex(ctx, argNodes[2]);
		if (colTyped.kind === 'error') { return colTyped; }
		col = colTyped.value;
		if (col < 0) { return officeFormulaErrorTyped('#REF!'); }
		row = rowArg;
	}
	else if (height === 1) { row = 1; col = rowArg; }
	else if (width === 1) { row = rowArg; col = 1; }
	else { row = rowArg; col = 0; }
	if (row > height || col > width) { return officeFormulaErrorTyped('#REF!'); }
	if (row === 0 && col === 0) {
		return { kind: 'range', sheet: range.sheet, r1: range.r1, r2: range.r2, c1: range.c1, c2: range.c2 };
	}
	if (row === 0) {
		return { kind: 'range', sheet: range.sheet, r1: range.r1, r2: range.r2, c1: range.c1 + col - 1, c2: range.c1 + col - 1 };
	}
	if (col === 0) {
		return { kind: 'range', sheet: range.sheet, r1: range.r1 + row - 1, r2: range.r1 + row - 1, c1: range.c1, c2: range.c2 };
	}
	return officeFormulaReadCellTyped(ctx, range.sheet, range.r1 + row - 1, range.c1 + col - 1);
}

function officeFormulaEvalMatch(ctx, argNodes) {
	if (argNodes.length < 2 || argNodes.length > 3) { return officeFormulaErrorTyped('#VALUE!'); }
	var lookup = officeFormulaEvalLookupScalar(ctx, argNodes[0]);
	if (lookup.kind === 'error') { return lookup; }
	var range = officeFormulaRangeArgValue(ctx, argNodes[1]);
	if (range.kind === 'error') { return range; }
	var height = range.r2 - range.r1 + 1;
	var width = range.c2 - range.c1 + 1;
	if (height !== 1 && width !== 1) { return officeFormulaErrorTyped('#VALUE!'); }
	var vecLength = height === 1 ? width : height;
	var matchType = 1;
	if (argNodes.length === 3) {
		var typeTyped = officeFormulaEvalLookupIndex(ctx, argNodes[2]);
		if (typeTyped.kind === 'error') { return typeTyped; }
		matchType = typeTyped.value > 0 ? 1 : (typeTyped.value < 0 ? -1 : 0);
	}
	var found = -1;
	for (var i = 0; i < vecLength; i++) {
		officeFormulaStep(ctx);
		var r = height === 1 ? range.r1 : range.r1 + i;
		var c = height === 1 ? range.c1 + i : range.c1;
		var candidate = officeFormulaReadCellTyped(ctx, range.sheet, r, c);
		if (candidate.kind === 'error') { return candidate; }
		if (matchType === 0) {
			if (officeFormulaLookupExactEqual(candidate, lookup)) { return officeFormulaFiniteNumber(i + 1); }
		}
		else if (officeFormulaLookupComparable(candidate, lookup)) {
			var cmp = officeFormulaCompareValues(candidate, lookup);
			if ((matchType > 0 && cmp <= 0) || (matchType < 0 && cmp >= 0)) { found = i; }
		}
	}
	if (found >= 0) { return officeFormulaFiniteNumber(found + 1); }
	return officeFormulaErrorTyped('#N/A');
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

function officeFormulaEvalCountif(ctx, argNodes) {
	if (argNodes.length !== 2) { return officeFormulaErrorTyped('#VALUE!'); }
	var critRange = officeFormulaRangeArgValue(ctx, argNodes[0]);
	if (critRange.kind === 'error') { return critRange; }
	var critTyped = officeFormulaEvalCriteriaArg(ctx, argNodes[1]);
	if (critTyped.kind === 'error') { return critTyped; }
	var crit = officeFormulaParseCriteria(critTyped);
	var height = critRange.r2 - critRange.r1 + 1;
	var width = critRange.c2 - critRange.c1 + 1;
	var count = 0;
	for (var dr = 0; dr < height; dr++) {
		for (var dc = 0; dc < width; dc++) {
			officeFormulaStep(ctx);
			var cell = officeFormulaReadCellTyped(ctx, critRange.sheet, critRange.r1 + dr, critRange.c1 + dc);
			if (cell.kind === 'error') { continue; }
			if (officeFormulaCriteriaMatch(cell, crit)) { count++; }
		}
	}
	return officeFormulaFiniteNumber(count);
}

function officeFormulaEvalCountifs(ctx, argNodes) {
	if (argNodes.length < 2 || argNodes.length % 2 !== 0) { return officeFormulaErrorTyped('#VALUE!'); }
	var pairs = [];
	for (var i = 0; i < argNodes.length; i += 2) {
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
	var count = 0;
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
				if (critCell.kind === 'error' || !officeFormulaCriteriaMatch(critCell, pair.criteria)) { matched = false; break; }
			}
			if (matched) { count++; }
		}
	}
	return officeFormulaFiniteNumber(count);
}

function officeFormulaEvalAverageif(ctx, argNodes) {
	if (argNodes.length !== 2 && argNodes.length !== 3) { return officeFormulaErrorTyped('#VALUE!'); }
	var critRange = officeFormulaRangeArgValue(ctx, argNodes[0]);
	if (critRange.kind === 'error') { return critRange; }
	var critTyped = officeFormulaEvalCriteriaArg(ctx, argNodes[1]);
	if (critTyped.kind === 'error') { return critTyped; }
	var crit = officeFormulaParseCriteria(critTyped);
	var avgRange = critRange;
	if (argNodes.length === 3) {
		avgRange = officeFormulaRangeArgValue(ctx, argNodes[2]);
		if (avgRange.kind === 'error') { return avgRange; }
	}
	var height = critRange.r2 - critRange.r1 + 1;
	var width = critRange.c2 - critRange.c1 + 1;
	var total = 0;
	var count = 0;
	for (var dr = 0; dr < height; dr++) {
		for (var dc = 0; dc < width; dc++) {
			officeFormulaStep(ctx);
			var critCell = officeFormulaReadCellTyped(ctx, critRange.sheet, critRange.r1 + dr, critRange.c1 + dc);
			if (critCell.kind === 'error') { continue; }
			if (!officeFormulaCriteriaMatch(critCell, crit)) { continue; }
			var avgCell = officeFormulaReadCellTyped(ctx, avgRange.sheet, avgRange.r1 + dr, avgRange.c1 + dc);
			if (avgCell.kind === 'error') { continue; }
			if (avgCell.kind === 'number') {
				total += avgCell.value;
				count++;
				if (!isFinite(total)) { return officeFormulaErrorTyped('#NUM!'); }
			}
		}
	}
	if (!count) { return officeFormulaErrorTyped('#DIV/0!'); }
	return officeFormulaFiniteNumber(total / count);
}

function officeFormulaEvalAverageifs(ctx, argNodes) {
	if (argNodes.length < 3 || argNodes.length % 2 === 0) { return officeFormulaErrorTyped('#VALUE!'); }
	var avgRange = officeFormulaRangeArgValue(ctx, argNodes[0]);
	if (avgRange.kind === 'error') { return avgRange; }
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
	var count = 0;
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
				if (critCell.kind === 'error' || !officeFormulaCriteriaMatch(critCell, pair.criteria)) { matched = false; break; }
			}
			if (!matched) { continue; }
			var avgCell = officeFormulaReadCellTyped(ctx, avgRange.sheet, avgRange.r1 + dr, avgRange.c1 + dc);
			if (avgCell.kind === 'error') { continue; }
			if (avgCell.kind === 'number') {
				total += avgCell.value;
				count++;
				if (!isFinite(total)) { return officeFormulaErrorTyped('#NUM!'); }
			}
		}
	}
	if (!count) { return officeFormulaErrorTyped('#DIV/0!'); }
	return officeFormulaFiniteNumber(total / count);
}

function officeFormulaEvalIferror(ctx, argNodes) {
	if (argNodes.length !== 2) { return officeFormulaErrorTyped('#VALUE!'); }
	var first = officeFormulaEvalNode(ctx, argNodes[0]);
	if (first && first.kind === 'error') { return officeFormulaEvalNode(ctx, argNodes[1]); }
	var scalarErr = officeFormulaScalarError(first);
	if (scalarErr) { return officeFormulaEvalNode(ctx, argNodes[1]); }
	return first;
}

// CONCAT and CONCATENATE share this one path in this house engine (a
// documented deviation from legacy Excel, where CONCATENATE took no ranges).
// Ranges iterate row-major over their stored bounds; the first error in
// argument / row-major order propagates.
function officeFormulaEvalConcat(ctx, argNodes) {
	if (!argNodes.length) { return officeFormulaErrorTyped('#VALUE!'); }
	var out = '';
	for (var a = 0; a < argNodes.length; a++) {
		var typed = officeFormulaEvalNode(ctx, argNodes[a]);
		if (typed.kind === 'error') { return typed; }
		if (typed.kind === 'range') {
			var bounds = officeFormulaStoredBounds(ctx, typed);
			for (var r = bounds.r1; r <= bounds.r2; r++) {
				for (var c = bounds.c1; c <= bounds.c2; c++) {
					officeFormulaStep(ctx);
					var cellTyped = officeFormulaReadCellTyped(ctx, typed.sheet, r, c);
					if (cellTyped.kind === 'error') { return cellTyped; }
					var cellText = officeFormulaToTextValue(cellTyped);
					if (cellText.kind === 'error') { return cellText; }
					out += cellText.value;
				}
			}
			continue;
		}
		var textTyped = officeFormulaToTextValue(typed);
		if (textTyped.kind === 'error') { return textTyped; }
		out += textTyped.value;
	}
	return officeFormulaTextTyped(out);
}

function officeFormulaEvalDate(ctx, argNodes) {
	if (argNodes.length !== 3) { return officeFormulaErrorTyped('#VALUE!'); }
	var numArgs = officeFormulaEvalNumberArgs(ctx, argNodes);
	if (numArgs.error) { return numArgs.error; }
	var is1904 = !!(ctx && ctx.date1904 === true);
	var y = officeFormulaTruncInt(numArgs.numbers[0]);
	var m = officeFormulaTruncInt(numArgs.numbers[1]);
	var d = officeFormulaTruncInt(numArgs.numbers[2]);
	if (y >= 0 && y <= 1899) { y += 1900; }
	if (y < 0 || y > 9999) { return officeFormulaErrorTyped('#NUM!'); }
	if (Math.abs(m) > 1200 || Math.abs(d) > 400000) { return officeFormulaErrorTyped('#NUM!'); }
	var monthOffset = officeFormulaFloorDiv(m - 1, 12);
	var normY = y + monthOffset;
	var normM = m - monthOffset * 12;
	var serial = officeFormulaSerialFirstOfMonth(normY, normM, is1904) + (d - 1);
	var maxSerial = is1904 ? 2957003 : 2958465;
	if (serial < 0 || serial > maxSerial) { return officeFormulaErrorTyped('#NUM!'); }
	return officeFormulaFiniteNumber(serial);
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
	var scalarArgs;
	var textTyped;
	var numTyped;
	var countValue;
	var startValue;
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
	if (name === 'COUNTIF') { return officeFormulaEvalCountif(ctx, args); }
	if (name === 'COUNTIFS') { return officeFormulaEvalCountifs(ctx, args); }
	if (name === 'AVERAGEIF') { return officeFormulaEvalAverageif(ctx, args); }
	if (name === 'AVERAGEIFS') { return officeFormulaEvalAverageifs(ctx, args); }
	if (name === 'IFERROR') { return officeFormulaEvalIferror(ctx, args); }
	if (name === 'VLOOKUP') { return officeFormulaEvalVlookup(ctx, args); }
	if (name === 'INDEX') { return officeFormulaEvalIndex(ctx, args); }
	if (name === 'MATCH') { return officeFormulaEvalMatch(ctx, args); }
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
	if (name === 'LEN' || name === 'UPPER' || name === 'LOWER' || name === 'TRIM') {
		if (args.length !== 1) { return officeFormulaErrorTyped('#VALUE!'); }
		scalarArgs = officeFormulaEvalScalarArgs(ctx, args);
		if (scalarArgs.error) { return scalarArgs.error; }
		textTyped = officeFormulaToTextValue(scalarArgs.values[0]);
		if (textTyped.kind === 'error') { return textTyped; }
		if (name === 'LEN') { return officeFormulaFiniteNumber(textTyped.value.length); }
		if (name === 'UPPER') { return officeFormulaTextTyped(textTyped.value.toUpperCase()); }
		if (name === 'LOWER') { return officeFormulaTextTyped(textTyped.value.toLowerCase()); }
		return officeFormulaTextTyped(textTyped.value.replace(/ +/g, ' ').replace(/^ +| +$/g, ''));
	}
	if (name === 'LEFT' || name === 'RIGHT') {
		if (args.length < 1 || args.length > 2) { return officeFormulaErrorTyped('#VALUE!'); }
		scalarArgs = officeFormulaEvalScalarArgs(ctx, args);
		if (scalarArgs.error) { return scalarArgs.error; }
		textTyped = officeFormulaToTextValue(scalarArgs.values[0]);
		if (textTyped.kind === 'error') { return textTyped; }
		countValue = 1;
		if (args.length === 2) {
			numTyped = officeFormulaToNumberValue(scalarArgs.values[1]);
			if (numTyped.kind === 'error') { return numTyped; }
			countValue = officeFormulaTruncInt(numTyped.value);
		}
		if (countValue < 0) { return officeFormulaErrorTyped('#VALUE!'); }
		if (name === 'LEFT') { return officeFormulaTextTyped(textTyped.value.slice(0, countValue)); }
		if (countValue === 0) { return officeFormulaTextTyped(''); }
		return officeFormulaTextTyped(textTyped.value.slice(-countValue));
	}
	if (name === 'MID') {
		if (args.length !== 3) { return officeFormulaErrorTyped('#VALUE!'); }
		scalarArgs = officeFormulaEvalScalarArgs(ctx, args);
		if (scalarArgs.error) { return scalarArgs.error; }
		textTyped = officeFormulaToTextValue(scalarArgs.values[0]);
		if (textTyped.kind === 'error') { return textTyped; }
		numTyped = officeFormulaToNumberValue(scalarArgs.values[1]);
		if (numTyped.kind === 'error') { return numTyped; }
		startValue = officeFormulaTruncInt(numTyped.value);
		numTyped = officeFormulaToNumberValue(scalarArgs.values[2]);
		if (numTyped.kind === 'error') { return numTyped; }
		countValue = officeFormulaTruncInt(numTyped.value);
		if (startValue < 1 || countValue < 0) { return officeFormulaErrorTyped('#VALUE!'); }
		return officeFormulaTextTyped(textTyped.value.slice(startValue - 1, startValue - 1 + countValue));
	}
	if (name === 'CONCAT' || name === 'CONCATENATE') {
		return officeFormulaEvalConcat(ctx, args);
	}
	if (name === 'DATE') { return officeFormulaEvalDate(ctx, args); }
	if (name === 'TODAY') {
		if (args.length !== 0) { return officeFormulaErrorTyped('#VALUE!'); }
		return officeFormulaFiniteNumber(typeof ctx.todaySerial === 'number' && isFinite(ctx.todaySerial) ? ctx.todaySerial : 0);
	}
	if (name === 'NOW') {
		if (args.length !== 0) { return officeFormulaErrorTyped('#VALUE!'); }
		countValue = typeof ctx.todaySerial === 'number' && isFinite(ctx.todaySerial) ? ctx.todaySerial : 0;
		startValue = typeof ctx.nowFrac === 'number' && isFinite(ctx.nowFrac) ? ctx.nowFrac : 0;
		return officeFormulaFiniteNumber(countValue + startValue);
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
		else if (node.type === 'name') {
			// A named range is a dependency too: recalculate its dependants when
			// a cell inside it changes.
			var nameCtx = { currentSheet: currentSheet, sheetByName: ctx.sheetByName, sheetByLower: ctx.sheetByLower, names: ctx.names };
			var namedRect = officeFormulaResolveName(nameCtx, node);
			if (namedRect) {
				rects.push({ sheet: namedRect.sheet, r1: namedRect.r1, r2: namedRect.r2, c1: namedRect.c1, c2: namedRect.c2 });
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
					if (officeFormulaAstHasUnknownName(info.ast, ctx, s)) { info.parseError = '#NAME?'; }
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
		var ctx = officeFormulaMakeContext(model, opts);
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
