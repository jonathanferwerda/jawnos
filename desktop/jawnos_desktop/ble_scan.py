"""Scan bookkeeping for the desktop BLE bridge.

BlueZ announces a device new to the adapter with ``InterfacesAdded``; a device
it already knows reports later changes, including RSSI, on
``PropertiesChanged``. A scan therefore has to merge partial property views
and keep the RSSI samples behind a single representative reading. This module
is pure Python and knows nothing about D-Bus, so those rules can be tested
without a radio.
"""


def rssi_value(props):
    """The RSSI as an int, or None when BlueZ has no measurement.

    BlueZ omits RSSI for a connected device and reports 0 for a peer with no
    BLE signal (a classic-only device). Neither is a distance, so both read as
    None rather than as a reading of zero.
    """
    try:
        value = int(props.get("RSSI"))
    except (TypeError, ValueError):
        return None
    return value if value != 0 else None


def event_fields(props):
    """``(name, uuids, manufacturer_data)`` as the scan event carries them."""
    name = props.get("Alias") or props.get("Name")
    # The service uuids a device advertises: a JawnOS board puts the Nordic
    # UART service in its advertising packet, so this tells one of its own from
    # the rest of the room without connecting.
    uuids = sorted(str(u).lower() for u in (props.get("UUIDs") or []))
    # Manufacturer-specific data is how a JawnOS device names itself without
    # relying on the Nordic UART service. BlueZ exposes it as
    # {company_id: bytes}; the manager matches the "JW" magic.
    manufacturer = {}
    for company, payload in (props.get("ManufacturerData") or {}).items():
        try:
            raw = bytes(bytearray(int(b) & 0xFF for b in payload))
        except (TypeError, ValueError):
            continue
        if raw:
            manufacturer[str(int(company))] = raw.hex()
    return (str(name) if name else None, uuids, manufacturer)


def descriptive_record(props):
    """The parts that, when they change, are worth a second scan event."""
    name, uuids, manufacturer = event_fields(props)
    return (name, tuple(uuids), tuple(sorted(manufacturer.items())))


def merge_props(base, changed, invalidated=()):
    """A full device view with a partial update (and invalidations) applied."""
    merged = dict(base or {})
    merged.update(changed or {})
    for key in invalidated or ():
        merged.pop(key, None)
    return merged


def median(values):
    """The middle reading, or the mean of the two middles for an even count."""
    values = [value for value in values if value is not None]
    if not values:
        return None
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return ordered[middle]
    return int(round((ordered[middle - 1] + ordered[middle]) / 2.0))


class ScanState(object):
    """One scan window: merged device views and the RSSI samples behind them."""

    def __init__(self):
        self.props = {}
        self.seen = {}
        self.samples = {}
        self.seed = {}
        self.paths = {}

    def reset(self):
        self.props.clear()
        self.seen.clear()
        self.samples.clear()
        self.seed.clear()
        self.paths.clear()

    def remember_path(self, path, address):
        address = (address or "").upper()
        if path and address:
            self.paths[str(path)] = address
        return address

    def address_for(self, path):
        return self.paths.get(str(path)) if path else None

    def observe(self, address, props, live=False, invalidated=(), path=None):
        """Record one view of a device.

        ``props`` is the full view from a seed or ``InterfacesAdded``, or the
        changed subset from ``PropertiesChanged``. Returns True when the scan
        should emit a device event now: the first sight of the address, or a
        change in the name, service uuids or manufacturer data. An RSSI on a
        live update is always a sample for the summary, even when the
        descriptive record did not change (the common case: every
        advertisement).
        """
        address = (address or "").upper()
        if not address:
            return False
        if path:
            self.paths[str(path)] = address
        full = merge_props(self.props.get(address), props, invalidated)
        self.props[address] = full
        # Only the incoming view says whether this update carries a reading;
        # the merged view may still hold an older RSSI.
        rssi = rssi_value(props)
        if rssi is not None:
            if live:
                self.samples.setdefault(address, []).append(rssi)
            else:
                self.seed[address] = rssi
        record = descriptive_record(full)
        if self.seen.get(address) == record:
            return False
        self.seen[address] = record
        return True

    def summary(self):
        """One representative reading per device with a real measurement.

        The live samples win over the cached seed: a seed may be minutes old,
        while the samples are this window's advertisements. A device seen only
        in the seed still reports the seed's RSSI, with ``samples`` 0.
        """
        out = []
        for address, props in self.props.items():
            samples = self.samples.get(address, [])
            seed = self.seed.get(address)
            if samples:
                value = median(samples)
                low, high = min(samples), max(samples)
                count = len(samples)
            elif seed is not None:
                value = low = high = seed
                count = 0
            else:
                continue
            out.append({
                "address": address,
                "props": props,
                "rssi": value,
                "rssi_min": low,
                "rssi_max": high,
                "samples": count,
            })
        return out
