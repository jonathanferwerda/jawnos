// recovery_asker_kem.js ROOT REQUEST_JSON OUT_JSON
// Runs public/js/universal/08_device_shares_shadow_mode.js under Node's WebCrypto
// (X25519 and ML-KEM-768) and exercises jawnosShareCrypto.wrap_alg3 with the Perl
// recipient keys in REQUEST_JSON (x_pub_raw_b64, kem_spki_b64, secret_b64): wraps
// the share as alg 3 (the Perl test unwraps it with house_key_unwrap), keeps the
// alg 1 wrap working, checks the blob shape and the refusal paths. Writes
// {results:[[name,ok,detail],...], blob3_b64, blob1_b64} to OUT_JSON.
'use strict';

const fs = require('fs');
const path = require('path');
const vm = require('vm');
const webcrypto = require('crypto').webcrypto;

const root = process.argv[2];
const reqFile = process.argv[3];
const outFile = process.argv[4];

function loadShareCrypto() {
	const jsFile = path.join(root, 'public/js/universal/08_device_shares_shadow_mode.js');
	const code = fs.readFileSync(jsFile, 'utf8');
	const sandbox = {
		window: { crypto: webcrypto, TextEncoder: TextEncoder, addEventListener: function () {} },
		crypto: webcrypto,
		TextEncoder: TextEncoder,
		TextDecoder: TextDecoder,
		Uint8Array: Uint8Array,
		ArrayBuffer: ArrayBuffer,
		Promise: Promise,
		Error: Error,
		Math: Math,
		Object: Object,
		String: String,
		document: { readyState: 'complete', addEventListener: function () {} },
		setTimeout: function () { return 0; },
		console: console,
		atob: function (s) { return Buffer.from(String(s || ''), 'base64').toString('binary'); },
		btoa: function (s) { return Buffer.from(String(s || ''), 'binary').toString('base64'); },
	};
	sandbox.self = sandbox;
	vm.createContext(sandbox);
	vm.runInContext(code, sandbox, { filename: jsFile });
	return sandbox.window.jawnosShareCrypto;
}

(async () => {
	const results = [];
	const check = (name, ok, detail) => results.push([name, !!ok, detail === undefined ? '' : String(detail)]);
	const out = { results, blob3_b64: '', blob1_b64: '' };
	const S = loadShareCrypto();
	check('jawnosShareCrypto exposes wrap_alg3', typeof S.wrap_alg3 === 'function');
	check('Node WebCrypto has ML-KEM-768 in this run', S.mlkemSupported());
	const req = JSON.parse(fs.readFileSync(reqFile, 'utf8'));
	try {
		out.blob3_b64 = await S.wrap_alg3(S.unb64(req.secret_b64), req.x_pub_raw_b64, req.kem_spki_b64);
		check('wrap_alg3 seals the share to the Perl recipient keys', typeof out.blob3_b64 === 'string' && out.blob3_b64.length > 0);
	} catch (e) { check('wrap_alg3 seals the share to the Perl recipient keys', false, e && e.message); }
	try {
		out.blob1_b64 = await S.wrap(S.unb64(req.secret_b64), req.x_pub_raw_b64);
		check('the alg 1 wrap still seals', typeof out.blob1_b64 === 'string' && out.blob1_b64.length > 0);
	} catch (e) { check('the alg 1 wrap still seals', false, e && e.message); }
	if (out.blob3_b64) {
		const raw = S.unb64(out.blob3_b64);
		check('the wrap_alg3 blob is JHKY1 with alg byte 3', String.fromCharCode.apply(null, raw.slice(0, 5)) === 'JHKY1' && raw[5] === 3, raw[5]);
		const ephLen = (raw[6] << 8) | raw[7];
		check('the blob carries a 44-byte ephemeral X25519 SPKI', ephLen === 44, ephLen);
		const off = 8 + ephLen;
		const kctLen = (raw[off] << 8) | raw[off + 1];
		check('and a 1088-byte ML-KEM-768 ciphertext', kctLen === 1088, kctLen);
		check('with the IV, tag and ciphertext after it', raw.length === off + 2 + 1088 + 12 + 16 + 32, raw.length);
	}
	try {
		const xp = await S.generate();
		const kp = await S.generateMlkem();
		const xSpki = await S.publicSpki(xp.publicKey);
		const xRaw = await S.publicRaw(xp.publicKey);
		const kemSpki = await S.publicSpki(kp.publicKey);
		const secret = new Uint8Array(32).fill(7);
		const b = await S.wrap_alg3(secret, S.b64(xRaw), S.b64(kemSpki));
		const opened = await S.unwrap(b, xp.privateKey, xSpki, kp.privateKey);
		check('JS wrap_alg3 round-trips through JS unwrap', S.b64(opened) === S.b64(secret));
	} catch (e) { check('JS wrap_alg3 round-trips through JS unwrap', false, e && e.message); }
	const rejects = async (name, fn) => {
		let threw = false, msg = '';
		try { await fn(); } catch (e) { threw = true; msg = (e && e.message) || ''; }
		check(name, threw, msg);
	};
	await rejects('wrap_alg3 refuses a short ML-KEM-768 key', () => S.wrap_alg3(new Uint8Array(4), req.x_pub_raw_b64, S.b64(new Uint8Array(100))));
	await rejects('wrap_alg3 refuses a short X25519 key', () => S.wrap_alg3(new Uint8Array(4), S.b64(new Uint8Array(10)), req.kem_spki_b64));
	fs.writeFileSync(outFile, JSON.stringify(out));
})().catch((e) => {
	fs.writeFileSync(outFile, JSON.stringify({ results: [['harness failed', false, String((e && e.stack) || e)]], blob3_b64: '', blob1_b64: '' }));
});
