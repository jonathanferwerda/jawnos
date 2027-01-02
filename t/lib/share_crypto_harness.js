// share_crypto_harness.js ROOT OUT.json
// Runs public/js/universal/08_device_shares_shadow_mode.js under Node's WebCrypto
// (X25519 and ML-KEM-768): generates JS share keys, has Perl wrap a share to the
// JS public keys (alg 3 hybrid and alg 1 legacy), unwraps both in JS, and
// exercises the refusal paths. Writes {results:[[name,ok,detail],...]} to OUT.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const vm = require('vm');
const { execFileSync } = require('child_process');
const webcrypto = require('crypto').webcrypto;

const root = process.argv[2];
const outFile = process.argv[3];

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
	const S = loadShareCrypto();
	check('jawnosShareCrypto exposes mlkemSupported and generateMlkem',
		typeof S.mlkemSupported === 'function' && typeof S.generateMlkem === 'function');
	check('WebCrypto ML-KEM-768 is available in this Node', S.mlkemSupported());

	const xpair = await S.generate();
	const xSpki = await S.publicSpki(xpair.publicKey);
	const xRaw = await S.publicRaw(xpair.publicKey);
	const kpair = await S.generateMlkem();
	const kemSpki = await S.publicSpki(kpair.publicKey);
	check('JS X25519 public SPKI is 44 bytes', xSpki.length === 44, xSpki.length);
	check('JS ML-KEM-768 public SPKI is 1206 bytes', kemSpki.length === 1206, kemSpki.length);

	const secret = webcrypto.getRandomValues(new Uint8Array(32));
	const reqFile = path.join(os.tmpdir(), 'share-wrap-req-' + process.pid + '.json');
	const respFile = path.join(os.tmpdir(), 'share-wrap-resp-' + process.pid + '.json');
	fs.writeFileSync(reqFile, JSON.stringify({
		x_pub_raw_b64: S.b64(xRaw),
		kem_spki_b64: S.b64(kemSpki),
		secret_b64: S.b64(secret),
	}));
	try {
		execFileSync('perl', [path.join(root, 't/lib/share_crypto_wrap.pl'), reqFile, respFile], {
			env: Object.assign({}, process.env, { JAWN_ROOT: root }),
			stdio: ['ignore', 'pipe', 'pipe'],
		});
	} catch (e) {
		check('the Perl wrap helper ran', false, e && (e.message + ' ' + (e.stderr ? e.stderr.toString() : '')));
	}
	let resp = {};
	try { resp = JSON.parse(fs.readFileSync(respFile, 'utf8')); } catch (e) { resp = { ok: 0, error: String(e) }; }
	try { fs.unlinkSync(reqFile); fs.unlinkSync(respFile); } catch (e) {}
	check('Perl accepted the JS ML-KEM-768 SPKI and wrapped the share', resp.ok && resp.kem_spki_accepted, resp.error || '');
	check('the Perl wrap is alg 3 (X25519 + ML-KEM-768 hybrid)', resp.alg3 === 3, resp.alg3);
	check('the Perl fallback wrap without the KEM half is alg 1', resp.alg1 === 1, resp.alg1);

	let plain3 = null, err3 = '';
	try { plain3 = await S.unwrap(resp.blob3_b64, xpair.privateKey, xSpki, kpair.privateKey); } catch (e) { err3 = e && e.message; }
	check('JS unwraps the Perl alg 3 hybrid blob to the share', plain3 && S.b64(plain3) === S.b64(secret), err3);

	let plain1 = null, err1 = '';
	try { plain1 = await S.unwrap(resp.blob1_b64, xpair.privateKey, xSpki); } catch (e) { err1 = e && e.message; }
	check('JS still unwraps a legacy alg 1 blob without a KEM key', plain1 && S.b64(plain1) === S.b64(secret), err1);

	const rejects = async (name, fn) => {
		let threw = false, msg = '';
		try { await fn(); } catch (e) { threw = true; msg = (e && e.message) || ''; }
		check(name, threw, msg);
	};
	const blob3 = S.unb64(resp.blob3_b64);
	const blen = blob3.length;
	await rejects('alg 3 refuses without the ML-KEM-768 private key',
		() => S.unwrap(resp.blob3_b64, xpair.privateKey, xSpki));
	const ephLen = (blob3[6] << 8) | blob3[7];
	const tampered = new Uint8Array(blob3);
	tampered[8 + ephLen + 2 + 10] ^= 0xff;
	await rejects('alg 3 refuses a tampered ML-KEM-768 ciphertext',
		() => S.unwrap(S.b64(tampered), xpair.privateKey, xSpki, kpair.privateKey));
	const otherX = await S.generate();
	await rejects('alg 3 refuses a different X25519 key',
		() => S.unwrap(resp.blob3_b64, otherX.privateKey, xSpki, kpair.privateKey));
	const badAlg = new Uint8Array(blob3);
	badAlg[5] = 4;
	await rejects('an unknown alg byte is refused',
		() => S.unwrap(S.b64(badAlg), xpair.privateKey, xSpki, kpair.privateKey));
	await rejects('a truncated alg 3 blob is refused',
		() => S.unwrap(S.b64(blob3.slice(0, blen - 20)), xpair.privateKey, xSpki, kpair.privateKey));
	const otherKem = await S.generateMlkem();
	await rejects('alg 3 refuses a different ML-KEM-768 key',
		() => S.unwrap(resp.blob3_b64, xpair.privateKey, xSpki, otherKem.privateKey));
	const shortKct = new Uint8Array(blob3);
	shortKct[8 + ephLen] = 0; shortKct[8 + ephLen + 1] = 44;
	await rejects('alg 3 refuses an ML-KEM ciphertext length that is not 1088',
		() => S.unwrap(S.b64(shortKct), xpair.privateKey, xSpki, kpair.privateKey));
	const badEph = new Uint8Array(blob3);
	badEph[7] = ephLen + 1;
	await rejects('alg 3 refuses an X25519 SPKI length that is not 44 bytes',
		() => S.unwrap(S.b64(badEph), xpair.privateKey, xSpki, kpair.privateKey));

	fs.writeFileSync(outFile, JSON.stringify({ results }));
})().catch((e) => {
	try { fs.writeFileSync(outFile, JSON.stringify({ results: [['harness', false, String((e && e.stack) || e)]] })); } catch (x) {}
	process.exit(1);
});
