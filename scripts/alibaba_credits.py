#!/usr/bin/env python3
"""Poll Alibaba Token Plan Credits through the official API or the console.

The Token Plan sk-sp API key does not expose the plan's remaining Credits. The
Model Studio OpenAPI's GetSubscriptionStats (version 2026-02-10) is tried when
an Alibaba Cloud AccessKey with modelstudio:GetSubscriptionStats is supplied in
ALIBABA_ACCESS_KEY_ID and ALIBABA_ACCESS_KEY_SECRET; it describes organization
seats, so a Personal plan can answer Success with no Data. In that case, and
when no AccessKey is set, this falls back to the signed-in Chromium profile:
it decrypts the console session cookies with the Chromium Safe Storage key
from the desktop keyring, asks the console for its CSRF token, and calls the
personal usage endpoint. It prints one JSON line:

  {"ok": true, "used_credits": ..., "total_credits": ..., "remaining_credits": ...,
   "percentage": ..., "reset_at": ..., "at": ..., "source": "accesskey"}

(or source "chromium"), or {"ok": false, "error": "..."} with exit 0. No cookie
or key is printed.
"""
import datetime
import hashlib
import hmac
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

ACCESS_KEY_API_HOST = "modelstudio.ap-southeast-1.aliyuncs.com"
ACCESS_KEY_API_PATH = "/tokenplan/subscription/stats"
ACCESS_KEY_ACTION = "GetSubscriptionStats"
ACCESS_KEY_VERSION = "2026-02-10"
CONSOLE_HOST = "modelstudio.console.alibabacloud.com"
CONSOLE_URL = "https://%s/ap-southeast-1/subscription/token-plan/personal/usage-detail" % CONSOLE_HOST
API_HOST = "bailian-singapore-cs.alibabacloud.com"
API = "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage"
REGION = "ap-southeast-1"
USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36"


def cookie_paths():
    home = os.path.expanduser("~")
    bases = [
        os.path.join(home, ".config", "chromium"),
        os.path.join(home, ".config", "google-chrome"),
        os.path.join(home, ".config", "chromium-browser"),
        os.path.join(home, ".config", "BraveSoftware", "Brave-Browser"),
        os.path.join(home, ".config", "microsoft-edge"),
    ]
    out = []
    for base in bases:
        for tail in (("Default", "Cookies"), ("Default", "Network", "Cookies"),
                     ("Profile 1", "Cookies"), ("Profile 1", "Network", "Cookies")):
            path = os.path.join(base, *tail)
            if os.path.isfile(path):
                out.append(path)
    return out


def keyring_passwords():
    out = []
    try:
        if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
            bus = "/run/user/%d/bus" % os.getuid()
            if os.path.exists(bus):
                os.environ["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=" + bus
        import gi
        gi.require_version("Secret", "1")
        from gi.repository import Secret
        service = Secret.Service.get_sync(Secret.ServiceFlags.LOAD_COLLECTIONS, None)
        for col in service.get_collections():
            for item in col.get_items():
                label = item.get_label() or ""
                attrs = item.get_attributes() or {}
                if "Safe Storage" in label or attrs.get("application") in ("chromium", "chrome"):
                    try:
                        item.load_secret_sync(None)
                        sec = item.get_secret().get()
                        if sec:
                            out.append(bytes(sec))
                    except Exception:
                        pass
    except Exception:
        pass
    out.append(b"peanuts")
    seen = set()
    uniq = []
    for p in out:
        if p not in seen:
            seen.add(p)
            uniq.append(p)
    return uniq


def try_decrypt(enc, host, password):
    try:
        from cryptography.hazmat.backends import default_backend
        from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    except Exception:
        return None
    if not enc or enc[:3] not in (b"v10", b"v11"):
        return None
    data = enc[3:]
    if not data or len(data) % 16:
        return None
    key = hashlib.pbkdf2_hmac("sha1", password, b"saltysalt", 1, 16)
    dec = Cipher(algorithms.AES(key), modes.CBC(b" " * 16), backend=default_backend()).decryptor()
    try:
        out = dec.update(data) + dec.finalize()
    except Exception:
        return None
    pad = out[-1]
    if pad < 1 or pad > 16 or out[-pad:] != bytes([pad]) * pad:
        return None
    plain = out[:-pad]
    digest = hashlib.sha256(host.encode("utf-8")).digest()
    if len(plain) >= 32 and plain[:32] == digest:
        plain = plain[32:]
    try:
        return plain.decode("utf-8")
    except Exception:
        return None


def read_cookies(path):
    db = path
    tmp = None
    try:
        con = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(path), uri=True, timeout=3)
        rows = con.execute(
            "select host_key, name, value, encrypted_value from cookies "
            "where host_key like '%alibabacloud%'"
        ).fetchall()
        con.close()
    except Exception:
        # Chromium may hold a write lock; read a copy of the cookie store.
        tmpdir = tempfile.mkdtemp(prefix="jawnos-alibaba-credits-")
        try:
            for name in ("Cookies", "Cookies-wal", "Cookies-shm"):
                src = os.path.join(os.path.dirname(path), name)
                if os.path.isfile(src):
                    shutil.copy2(src, os.path.join(tmpdir, name))
            db = os.path.join(tmpdir, "Cookies")
            con = sqlite3.connect(db, timeout=3)
            rows = con.execute(
                "select host_key, name, value, encrypted_value from cookies "
                "where host_key like '%alibabacloud%'"
            ).fetchall()
            con.close()
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
    passwords = keyring_passwords()
    cookies = []
    for host, name, value, enc in rows:
        val = value if value else None
        if val is None and enc:
            for password in passwords:
                val = try_decrypt(enc, host, password)
                if val is not None:
                    break
        if val is not None:
            cookies.append((host, name, val))
    return cookies


def cookie_header(cookies, host):
    parts = []
    for chost, name, value in cookies:
        if chost == host or (chost.startswith(".") and (host == chost[1:] or host.endswith(chost))):
            parts.append(name + "=" + value)
    return "; ".join(parts)


def http_post(url, headers, data):
    req = urllib.request.Request(url, data=data.encode("utf-8"), headers=headers, method="POST")
    with urllib.request.urlopen(req, timeout=25) as res:
        return res.status, res.read().decode("utf-8", "replace"), res.geturl()


def http_get(url, headers):
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=25) as res:
        return res.status, res.read().decode("utf-8", "replace"), res.geturl()


def _number(value):
    try:
        number = float(value)
    except Exception:
        return None
    if number != number or number in (float("inf"), float("-inf")):
        return None
    return number


def _time_ms(value):
    number = _number(value)
    if number is None or number <= 0:
        return None
    number = int(number)
    return number * 1000 if number < 100000000000 else number


def acs3_headers(access_key_id, access_key_secret, date, nonce):
    payload_hash = hashlib.sha256(b"").hexdigest()
    headers = {
        "accept": "application/json",
        "host": ACCESS_KEY_API_HOST,
        "x-acs-action": ACCESS_KEY_ACTION,
        "x-acs-content-sha256": payload_hash,
        "x-acs-date": date,
        "x-acs-signature-nonce": nonce,
        "x-acs-version": ACCESS_KEY_VERSION,
    }
    keys = sorted(headers)
    canonical_headers = "".join("%s:%s\n" % (key, headers[key].strip()) for key in keys)
    signed_headers = ";".join(keys)
    canonical_request = "\n".join([
        "GET",
        ACCESS_KEY_API_PATH,
        "",
        canonical_headers,
        signed_headers,
        payload_hash,
    ])
    hashed = hashlib.sha256(canonical_request.encode("utf-8")).hexdigest()
    string_to_sign = "ACS3-HMAC-SHA256\n" + hashed
    signature = hmac.new(
        access_key_secret.encode("utf-8"), string_to_sign.encode("utf-8"), hashlib.sha256
    ).hexdigest()
    headers["authorization"] = (
        "ACS3-HMAC-SHA256 Credential=%s,SignedHeaders=%s,Signature=%s"
        % (access_key_id, signed_headers, signature)
    )
    return headers


def parse_subscription_stats(doc):
    if not isinstance(doc, dict):
        return {"ok": False, "error": "GetSubscriptionStats returned non-JSON"}
    data = doc.get("Data")
    if not isinstance(data, dict):
        message = doc.get("Message") or doc.get("Code") or "no subscription data"
        return {"ok": False, "error": ("GetSubscriptionStats: " + str(message))[:180]}
    items = data.get("Items")
    if not isinstance(items, list):
        items = []
    total = 0.0
    remaining = 0.0
    seen_total = False
    seen_remaining = False
    resets = []
    for item in items:
        if not isinstance(item, dict):
            continue
        seat_credits = _number(item.get("SeatCredits"))
        seat_remaining = _number(item.get("SeatRemainingCredits"))
        if seat_credits is not None:
            total += seat_credits
            seen_total = True
        if seat_remaining is not None:
            remaining += seat_remaining
            seen_remaining = True
        refresh = _time_ms(item.get("SeatRefreshTime"))
        if refresh is not None:
            resets.append(refresh)
    if not seen_total:
        seat_credits = _number(data.get("SeatCredits"))
        if seat_credits is not None:
            total = seat_credits
            seen_total = True
    if not seen_remaining:
        seat_remaining = _number(data.get("SeatRemainingCredits"))
        if seat_remaining is not None:
            remaining = seat_remaining
            seen_remaining = True
    if not seen_total or total <= 0:
        return {"ok": False, "error": "GetSubscriptionStats reported no seat Credits"}
    if not seen_remaining:
        return {"ok": False, "error": "GetSubscriptionStats reported no remaining Credits"}
    if remaining < 0:
        remaining = 0.0
    if remaining > total:
        remaining = total
    used = max(0.0, total - remaining)
    reset_at = min(resets) if resets else _time_ms(data.get("SubscriptionEndTime"))
    return {
        "ok": True,
        "source": "accesskey",
        "at": int(time.time() * 1000),
        "used_credits": used,
        "total_credits": total,
        "remaining_credits": remaining,
        "percentage": (used / total) * 100.0,
        "reset_at": reset_at,
    }


def poll_access_key(access_key_id, access_key_secret):
    date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    headers = acs3_headers(access_key_id, access_key_secret, date, str(uuid.uuid4()))
    url = "https://%s%s" % (ACCESS_KEY_API_HOST, ACCESS_KEY_API_PATH)
    try:
        req = urllib.request.Request(url, headers=headers, method="GET")
        with urllib.request.urlopen(req, timeout=25) as res:
            status = res.status
            text = res.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        status = exc.code
        text = exc.read().decode("utf-8", "replace")
    except Exception as exc:
        return {"ok": False, "error": ("GetSubscriptionStats request failed: " + type(exc).__name__)[:180]}
    if status != 200:
        try:
            err = json.loads(text)
            message = err.get("Message") or err.get("Code") or ("HTTP %d" % status)
        except Exception:
            message = "HTTP %d" % status
        return {"ok": False, "error": ("GetSubscriptionStats: " + str(message))[:180]}
    try:
        doc = json.loads(text)
    except Exception:
        return {"ok": False, "error": "GetSubscriptionStats returned non-JSON"}
    return parse_subscription_stats(doc)


def find_credits(obj):
    if isinstance(obj, dict):
        if "per1MonthUsedCredits" in obj and "per1MonthTotalCredits" in obj:
            return obj
        for val in obj.values():
            found = find_credits(val)
            if found:
                return found
    elif isinstance(obj, list):
        for val in obj:
            found = find_credits(val)
            if found:
                return found
    return None


def poll_chromium():
    paths = cookie_paths()
    if not paths:
        return {"ok": False, "error": "no Chromium cookie store found"}
    cookies = []
    for path in paths:
        try:
            cookies = read_cookies(path)
        except Exception:
            cookies = []
        if cookies:
            break
    if not cookies:
        return {"ok": False, "error": "no Alibaba session cookies found"}
    # The page carries the per-session CSRF token used by the console API.
    headers = {
        "Cookie": cookie_header(cookies, CONSOLE_HOST),
        "User-Agent": USER_AGENT,
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    }
    status, html, final_url = http_get(CONSOLE_URL, headers)
    if "login" in final_url and "modelstudio.console" not in final_url:
        return {"ok": False, "error": "Alibaba console session is not signed in"}
    match = re.search(r"SEC_TOKEN\s*:\s*[\"']([^\"']+)[\"']", html)
    if not match:
        return {"ok": False, "error": "Alibaba console page did not carry a CSRF token"}
    sec_token = match.group(1)
    cur = re.search(r"CURRENT_PK\s*:\s*[\"']([^\"']+)[\"']", html)
    main_uid = cur.group(1) if cur else ""
    prod = re.search(r"AliyunProduct\s*:\s*[\"']([^\"']+)[\"']", html)
    product = prod.group(1) if prod else "sfm_bailian"
    ver = re.search(r"version\s*:\s*[\"']([0-9][0-9.]*)[\"']", html)
    version = ver.group(1) if ver else "6.6.0"
    cna = ""
    for chost, name, value in cookies:
        if name == "cna" and (chost == ".alibabacloud.com" or chost == "alibabacloud.com"):
            cna = value
            break
    api_headers = {
        "Cookie": cookie_header(cookies, API_HOST),
        "Content-Type": "application/x-www-form-urlencoded",
        "Origin": "https://" + CONSOLE_HOST,
        "Referer": CONSOLE_URL,
        "User-Agent": USER_AGENT,
    }
    corner = {
        "feTraceId": str(uuid.uuid4()),
        "feURL": CONSOLE_URL,
        "protocol": "V2",
        "console": "ONE_CONSOLE",
        "domain": CONSOLE_HOST,
        "consoleSite": "MODELSTUDIO_ALBABACLOUD",
        "userNickName": "",
        "userPrincipalName": "",
        "xsp_lang": "en",
        "mainUid": main_uid,
        "X-Anonymous-Id": cna,
    }
    params = {
        "Api": API,
        "V": "1.0",
        "Data": {"cornerstoneParam": corner},
    }
    body = urllib.parse.urlencode({
        "sec_token": sec_token,
        "region": REGION,
        "params": json.dumps(params, separators=(",", ":")),
    })
    url = ("https://%s/data/api.json?action=IntlBroadScopeAspnGateway&product=%s&api=%s&_v=%s"
           % (API_HOST, urllib.parse.quote(product, safe=""), urllib.parse.quote(API, safe=""), urllib.parse.quote(version, safe="")))
    status, text, _ = http_post(url, api_headers, body)
    if status != 200:
        return {"ok": False, "error": "console API answered HTTP %d" % status}
    try:
        doc = json.loads(text)
    except Exception:
        return {"ok": False, "error": "console API returned non-JSON"}
    credits = find_credits(doc)
    if not credits:
        return {"ok": False, "error": "console API reported no Token Plan usage"}
    try:
        used = float(credits.get("per1MonthUsedCredits"))
        total = float(credits.get("per1MonthTotalCredits"))
    except Exception:
        return {"ok": False, "error": "console API returned unreadable Credits"}
    if total <= 0 or used < 0:
        return {"ok": False, "error": "console API returned invalid Credits"}
    remaining = max(0.0, total - used)
    reset = credits.get("per1MonthResetTime")
    try:
        reset_at = int(reset) if reset is not None else None
    except Exception:
        reset_at = None
    return {
        "ok": True,
        "source": "chromium",
        "at": int(time.time() * 1000),
        "used_credits": used,
        "total_credits": total,
        "remaining_credits": remaining,
        "percentage": (used / total) * 100.0,
        "reset_at": reset_at,
    }


def poll():
    access_key_error = ""
    access_key_id = (os.environ.get("ALIBABA_ACCESS_KEY_ID") or "").strip()
    access_key_secret = (os.environ.get("ALIBABA_ACCESS_KEY_SECRET") or "").strip()
    if access_key_id and access_key_secret:
        result = poll_access_key(access_key_id, access_key_secret)
        if result.get("ok"):
            return result
        access_key_error = result.get("error") or "GetSubscriptionStats returned no reading"
    # GetSubscriptionStats describes organization seats; a Personal plan has
    # none, so keep the signed-in console read as the fallback.
    result = poll_chromium()
    if not result.get("ok") and access_key_error:
        fallback = result.get("error") or "no browser reading"
        result["error"] = (fallback + "; " + access_key_error)[:240]
    return result


def main():
    try:
        result = poll()
    except Exception as exc:
        message = str(exc)
        # Never echo a URL query or header into the answer.
        result = {"ok": False, "error": ("poll failed: " + message)[:180]}
    sys.stdout.write(json.dumps(result, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    main()
