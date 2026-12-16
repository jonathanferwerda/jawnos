"""The gateway's BLE beacon.

The phone ranks its IVR candidates by the advertisement RSSI of each gateway.
The watch/board payload ("JW") is deliberately not used here: the manager's
adoption scan would try to connect to the gateway as if it were a board. The
gateway beacon carries a gateway service UUID, a "JG" manufacturer payload and
the adapter's own name, which is the name ``phone.ivr_machines`` already
matches.
"""

GATEWAY_SERVICE = "6e400010-b5a3-f393-e0a9-e50e24dcca9e"
GATEWAY_MAGIC = b"JG"
GATEWAY_VERSION = 1
# The advertising payload is 31 bytes; the flags and the UUID leave room for a
# name this long. The adapter names in use are much shorter.
MAX_NAME = 29


def local_name(name):
    """The name the beacon shows: the adapter's, or a stable fallback."""
    name = (name or "").strip()
    if not name:
        name = "jawnos-gateway"
    return name[:MAX_NAME]


def adapter_name(props, fallback=""):
    """The adapter's advertised name: the Alias the phone bonds to.

    BlueZ's Adapter1.Name is the machine's host name ("table"); the Alias is
    the name the firmware/btmgmt set and the phone sees when it bonds
    ("jawnos-table"). The beacon must match the latter.
    """
    props = props or {}
    return local_name(str(props.get("Alias") or props.get("Name") or fallback))


def gateway_props(name):
    """The advertisement's properties, in the shape the D-Bus object exports."""
    return {
        "Type": "peripheral",
        "LocalName": local_name(name),
        "ServiceUUIDs": [GATEWAY_SERVICE],
        "ManufacturerData": {0xFFFF: GATEWAY_MAGIC + bytes([GATEWAY_VERSION])},
        "Includes": ["local-name"],
    }
