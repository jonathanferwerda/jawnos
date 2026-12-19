---
name: phone-reception
description: Work on phone reception (screened calls) — the app answering, the Bluetooth gateway playing prompts and recording a caller's name, and the Sco/Reception code and docs.
---

# Phone reception (screened calls)

A screened call is answered by the app and carried over Bluetooth to a gateway that plays the house's
prompts and records the caller's name. Setup/limits: `docs/reception.md`; code: `lib/JawnOS/Sco/`,
`perl/Sco.pl`, `perl/Reception.pl`, `perl/sco/sco_helper.c`.
