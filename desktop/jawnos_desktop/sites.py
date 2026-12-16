"""Site keys for usage accounting, shared by Browse and the Sway watcher.

``registrable_domain`` is the eTLD+1 stored as a ``usage_sessions.key_name``
for ``kind='site'``; ``normalise_url`` turns an address-bar string into an
http(s) URL. The suffix list is the compact public-suffix set the native
browser already used; a host whose suffix is missing falls back to its last two
labels, which is the usual answer.
"""

import ipaddress
import urllib.parse

MULTI_LABEL_SUFFIXES = frozenset("""
ac.uk co.uk gov.uk ltd.uk me.uk net.uk nhs.uk org.uk plc.uk police.uk sch.uk
com.au net.au org.au edu.au gov.au id.au asn.au
co.nz net.nz org.nz govt.nz ac.nz geek.nz gen.nz kiwi.nz maori.nz school.nz
co.jp ne.jp or.jp ac.jp ad.jp ed.jp go.jp gr.jp lg.jp
com.br net.br org.br gov.br edu.br mil.br
com.cn net.cn org.cn gov.cn edu.cn ac.cn
com.hk net.hk org.hk gov.hk edu.hk idv.hk
com.tw net.tw org.tw gov.tw edu.tw idv.tw
com.sg net.sg org.sg gov.sg edu.sg per.sg
com.my net.my org.my gov.my edu.my
co.in net.in org.in firm.in gen.in ind.in gov.in ac.in edu.in res.in
co.id net.id org.id web.id ac.id sch.id go.id mil.id
co.kr ne.kr or.kr re.kr pe.kr go.kr mil.kr ac.kr
com.mx net.mx org.mx edu.mx gob.mx
com.ar net.ar org.ar gob.ar edu.ar
com.co net.co org.co edu.co gov.co
com.pe net.pe org.pe edu.pe gob.pe
com.ve net.ve org.ve edu.ve gov.ve
com.ec net.ec org.ec edu.ec gob.ec
com.uy net.uy org.uy edu.uy gub.uy
com.py net.py org.py edu.py gov.py
com.bo net.bo org.bo edu.bo gov.bo
com.do net.do org.do edu.do gov.do
com.gt net.gt org.gt edu.gt gob.gt
com.sv net.sv org.sv edu.sv gob.sv
com.ni net.ni org.ni edu.ni gob.ni
com.pa net.pa org.pa edu.pa gob.pa
com.ht net.ht org.ht edu.ht gob.ht
com.eg net.eg org.eg edu.eg gov.eg
com.sa net.sa org.sa edu.sa gov.sa
com.tr net.tr org.tr edu.tr gov.tr av.tr bbs.tr bel.tr biz.tr gen.tr
com.ua net.ua org.ua edu.ua gov.ua in.ua
com.ru net.ru org.ru pp.ru
com.pl net.pl org.pl biz.pl info.pl waw.pl
co.za net.za org.za gov.za ac.za edu.za web.za
co.ke net.ke org.ke go.ke ac.ke sc.ke
co.tz net.tz org.tz go.tz ac.tz sc.tz
co.ug net.ug org.ug go.ug ac.ug sc.ug
co.zw net.zw org.zw gov.zw ac.zw
co.ma net.ma org.ma gov.ma ac.ma press.ma
co.il net.il org.il gov.il ac.il edu.il muni.il
co.th net.th org.th gov.th ac.th in.th
co.uz net.uz org.uz
co.mz net.mz org.mz gov.mz ac.mz edu.mz
co.ao net.ao org.ao gov.ao ed.ao
co.bw net.bw org.bw gov.bw ac.bw
co.vi net.vi org.vi gov.vi ac.vi
com.ng net.ng org.ng gov.ng edu.ng
com.gh net.gh org.gh gov.gh edu.gh
com.pk net.pk org.pk gov.pk edu.pk
com.bd net.bd org.bd gov.bd edu.bd
com.np net.np org.np gov.np edu.np
com.lk net.lk org.lk gov.lk edu.lk
com.mm net.mm org.mm gov.mm edu.mm
com.kh net.kh org.kh gov.kh edu.kh
com.la net.la org.la edu.la gov.la
com.mo net.mo org.mo gov.mo edu.mo
com.ph net.ph org.ph gov.ph edu.ph
com.vn net.vn org.vn gov.vn edu.vn
com.af net.af org.af gov.af edu.af
com.ag net.ag org.ag edu.ag gov.ag
com.bz net.bz org.bz edu.bz gov.bz
com.cu net.cu org.cu edu.cu gov.cu
com.cy net.cy org.cy ac.cy gov.cy
com.dm net.dm org.dm edu.dm gov.dm
com.fj net.fj org.fj ac.fj gov.fj
com.gd net.gd org.gd edu.gd gov.gd
com.gy net.gy org.gy edu.gy gov.gy
com.jm net.jm org.jm edu.jm gov.jm
com.kn net.kn org.kn edu.kn gov.kn
com.lc net.lc org.lc edu.lc gov.lc
com.mt net.mt org.mt edu.mt gov.mt
com.pr net.pr org.pr edu.pr gov.pr
com.tt net.tt org.tt co.tt edu.tt gov.tt
com.vc net.vc org.vc edu.vc gov.vc
""".split())


def registrable_domain(uri):
    """The site key for usage: eTLD+1, or an IP literal as itself."""
    try:
        host = urllib.parse.urlsplit(uri or "").hostname or ""
    except ValueError:
        return ""
    host = host.strip().strip("[]").rstrip(".").lower()
    if not host:
        return ""
    try:
        return str(ipaddress.ip_address(host))
    except ValueError:
        pass
    labels = host.split(".")
    if len(labels) <= 2:
        return host
    if ".".join(labels[-2:]) in MULTI_LABEL_SUFFIXES:
        return ".".join(labels[-3:])
    return ".".join(labels[-2:])


def normalise_url(text):
    """An address from the URL bar, or None when it is not http(s).

    A bare host (``example.com``, ``example.com:8080``) becomes https. A phrase
    or a non-http scheme is refused; :func:`address_url` is what the address
    bar uses to turn a phrase into a search.
    """
    text = (text or "").strip()
    if not text:
        return None
    if "://" in text:
        try:
            parts = urllib.parse.urlsplit(text)
        except ValueError:
            return None
        if parts.scheme.lower() in ("http", "https") and parts.netloc:
            return text
        return None
    if any(ch.isspace() for ch in text):
        return None
    host = text.split("/", 1)[0]
    bare = host
    if bare.startswith("["):
        bare = bare.split("]", 1)[0] + "]"
    elif ":" in bare:
        bare = bare.rsplit(":", 1)[0]
    bare = bare.strip("[]")
    if "." not in bare and bare.lower() not in ("localhost",):
        try:
            ipaddress.ip_address(bare)
        except ValueError:
            return None
    return "https://" + text
