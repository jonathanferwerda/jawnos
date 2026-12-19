// ESP-NOW peer mesh (T-Watch side).
//
// Shared JWNP v1 packet layout. The identical constants and packed struct live
// in jt/jt_20_espnow.ino; keep the two files in step. ESP32 is little-endian, so
// the packed fields travel in native byte order.
//
// This part is added on demand only when WiFi already has a mode (WiFi.getMode()
// != WIFI_OFF): it never changes the WiFi mode or starts a join and leaves the
// existing station/AP, BLE and light-sleep paths alone. If WiFi is off or init
// fails, the loop retries on a timer and does nothing else.
#include <esp_now.h>
#include <esp_wifi.h>
#include <stdarg.h>
#include <string.h>

#define ESPNOW_MAGIC               0x4A574E50UL   // 'JWNP'
#define ESPNOW_VERSION             1
#define ESPNOW_KIND_PING           1
#define ESPNOW_KIND_PONG           2
#define ESPNOW_PURPOSE_WATCH       1
#define ESPNOW_PURPOSE_DECK        2
#define ESPNOW_CHIP_ID_LEN         16
#define ESPNOW_PING_INTERVAL_MS    5000UL
#define ESPNOW_INIT_RETRY_MS       5000UL
#define ESPNOW_PEER_SLOTS          8
#define ESPNOW_PEER_LEASE_MS       70000UL

// Packed fixed-size fields, 36 bytes (well under the 250-byte v1 limit):
//   magic(4) version(1) kind(1) purpose(1) reserved(1)
//   chip_id(16, ASCII NUL padded) origin(2) reserved2(2)
//   seq(4) uptime_ms(4)
typedef struct __attribute__((packed)) {
  uint32_t magic;
  uint8_t version;
  uint8_t kind;
  uint8_t purpose;
  uint8_t reserved;
  char chip_id[ESPNOW_CHIP_ID_LEN];
  uint16_t origin;
  uint16_t reserved2;
  uint32_t seq;
  uint32_t uptime_ms;
} EspNowMeshPacket;

static_assert(sizeof(EspNowMeshPacket) <= 250, "ESP-NOW packet exceeds the 250-byte v1 payload");

typedef struct {
  uint8_t mac[6];
  char chip[ESPNOW_CHIP_ID_LEN];
  uint8_t kind;
  uint8_t purpose;
  uint16_t origin;
  uint32_t seq;
  uint32_t uptime_ms;
  int32_t rssi;
} EspNowRxSnapshot;

static const uint8_t ESPNOW_BROADCAST[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};

static bool espnow_on = true;
static bool espnow_ready = false;
static uint32_t espnow_next_retry = 0;
static uint32_t espnow_last_ping = 0;
static uint32_t espnow_seq = 0;

static volatile uint32_t espnow_rx_ping = 0;
static volatile uint32_t espnow_rx_pong = 0;
static volatile uint32_t espnow_tx = 0;
static volatile uint32_t espnow_tx_fail = 0;
static volatile int32_t espnow_last_rssi = 0;

static portMUX_TYPE espnow_mux = portMUX_INITIALIZER_UNLOCKED;
static EspNowRxSnapshot espnow_rx_snap = {};
static volatile bool espnow_rx_pending = false;

// Safe to call from setup(), loop() and the USB console; never from the callback.
static void espnow_log(const char *fmt, ...) {
  char buf[192];
  va_list args;
  va_start(args, fmt);
  vsnprintf(buf, sizeof(buf), fmt, args);
  va_end(args);
  Serial.println(buf);
}

static void espnow_on_sent(const esp_now_send_info_t *tx_info, esp_now_send_status_t status) {
  (void)tx_info;
  if (status != ESP_NOW_SEND_SUCCESS) {
    espnow_tx_fail = espnow_tx_fail + 1;
  }
}


// Recently heard peers, kept on the loop side from the callback's snapshot so
// /device_query can report direct ESP-NOW links without touching the callback.
typedef struct {
  uint8_t mac[6];
  char chip[ESPNOW_CHIP_ID_LEN];
  uint8_t purpose;
  uint8_t kind;
  uint16_t seq;
  int32_t rssi;
  uint32_t seen_ms;
} EspNowPeer;

static EspNowPeer espnow_peers[ESPNOW_PEER_SLOTS] = {};

static void espnow_peer_record(const uint8_t *mac, const char *chip,
                                 uint8_t purpose, uint8_t kind,
                                 uint16_t seq, int32_t rssi, uint32_t now) {
  int slot = -1;
  int free_slot = -1;
  for (int i = 0; i < ESPNOW_PEER_SLOTS; i++) {
    if (espnow_peers[i].seen_ms == 0) {
      if (free_slot < 0) { free_slot = i; }
      continue;
    }
    if (chip[0] != '\0' && strncmp(espnow_peers[i].chip, chip, ESPNOW_CHIP_ID_LEN) == 0) {
      slot = i;
      break;
    }
    if (memcmp(espnow_peers[i].mac, mac, 6) == 0) {
      slot = i;
      break;
    }
  }
  if (slot < 0) {
    slot = free_slot;
    if (slot < 0) {
      slot = 0;
      for (int i = 1; i < ESPNOW_PEER_SLOTS; i++) {
        if ((int32_t)(espnow_peers[i].seen_ms - espnow_peers[slot].seen_ms) < 0) {
          slot = i;
        }
      }
    }
    memset(&espnow_peers[slot], 0, sizeof(EspNowPeer));
  }
  memcpy(espnow_peers[slot].mac, mac, 6);
  strncpy(espnow_peers[slot].chip, chip, ESPNOW_CHIP_ID_LEN - 1);
  espnow_peers[slot].chip[ESPNOW_CHIP_ID_LEN - 1] = '\0';
  espnow_peers[slot].purpose = purpose;
  espnow_peers[slot].kind = kind;
  espnow_peers[slot].seq = seq;
  espnow_peers[slot].rssi = rssi;
  espnow_peers[slot].seen_ms = now;
}

// WiFi-task context: only parse and snapshot volatile state. No allocation, no
// logging print and no blocking call here; the loop logs and answers pings.
static void espnow_on_recv(const esp_now_recv_info_t *info, const uint8_t *data, int len) {
  if (!info || !data || len != (int)sizeof(EspNowMeshPacket)) { return; }
  EspNowMeshPacket pkt;
  memcpy(&pkt, data, sizeof(pkt));
  if (pkt.magic != ESPNOW_MAGIC || pkt.version != ESPNOW_VERSION) { return; }
  if (pkt.kind != ESPNOW_KIND_PING && pkt.kind != ESPNOW_KIND_PONG) { return; }
  int32_t rssi = info->rx_ctrl ? (int32_t)info->rx_ctrl->rssi : 0;
  portENTER_CRITICAL(&espnow_mux);
  if (pkt.kind == ESPNOW_KIND_PING) {
    espnow_rx_ping = espnow_rx_ping + 1;
  }
  else {
    espnow_rx_pong = espnow_rx_pong + 1;
  }
  espnow_last_rssi = rssi;
  if (info->src_addr) {
    memcpy(espnow_rx_snap.mac, info->src_addr, 6);
  }
  else {
    memset(espnow_rx_snap.mac, 0, 6);
  }
  memcpy(espnow_rx_snap.chip, pkt.chip_id, ESPNOW_CHIP_ID_LEN);
  espnow_rx_snap.chip[ESPNOW_CHIP_ID_LEN - 1] = '\0';
  espnow_rx_snap.kind = pkt.kind;
  espnow_rx_snap.purpose = pkt.purpose;
  espnow_rx_snap.origin = pkt.origin;
  espnow_rx_snap.seq = pkt.seq;
  espnow_rx_snap.uptime_ms = pkt.uptime_ms;
  espnow_rx_snap.rssi = rssi;
  espnow_rx_pending = true;
  portEXIT_CRITICAL(&espnow_mux);
}

static bool espnow_add_broadcast_peer() {
  if (esp_now_is_peer_exist(ESPNOW_BROADCAST)) { return true; }
  esp_now_peer_info_t peer = {};
  memcpy(peer.peer_addr, ESPNOW_BROADCAST, 6);
  peer.channel = 0;              // 0 = follow the current WiFi channel
  peer.ifidx = WIFI_IF_STA;      // default station interface
  peer.encrypt = false;
  return esp_now_add_peer(&peer) == ESP_OK;
}

static void espnow_teardown(const char *why) {
  if (!espnow_ready) { return; }
  esp_now_unregister_recv_cb();
  esp_now_unregister_send_cb();
  esp_now_deinit();
  espnow_ready = false;
  espnow_next_retry = millis() + ESPNOW_INIT_RETRY_MS;
  espnow_log("[espnow] stopped (%s)", why);
}

static bool espnow_try_init() {
  if (espnow_ready) { return true; }
  if (!espnow_on) { return false; }
  if (WiFi.getMode() == WIFI_OFF) {
    espnow_next_retry = millis() + ESPNOW_INIT_RETRY_MS;
    return false;
  }
  esp_err_t err = esp_now_init();
  if (err != ESP_OK) {
    // A WiFi stop/start cycle can leave a stale ESP-NOW state; clear it and
    // retry on the next tick rather than blocking.
    esp_now_deinit();
    espnow_next_retry = millis() + ESPNOW_INIT_RETRY_MS;
    espnow_log("[espnow] init failed err=%d (retry in %u ms)",
               (int)err, (unsigned)ESPNOW_INIT_RETRY_MS);
    return false;
  }
  esp_now_register_recv_cb(espnow_on_recv);
  esp_now_register_send_cb(espnow_on_sent);
  if (!espnow_add_broadcast_peer()) {
    esp_now_unregister_recv_cb();
    esp_now_unregister_send_cb();
    esp_now_deinit();
    espnow_next_retry = millis() + ESPNOW_INIT_RETRY_MS;
    espnow_log("[espnow] init failed: broadcast peer (retry in %u ms)",
               (unsigned)ESPNOW_INIT_RETRY_MS);
    return false;
  }
  espnow_ready = true;
  espnow_last_ping = millis();
  espnow_next_retry = espnow_last_ping + ESPNOW_INIT_RETRY_MS;
  String chip = chip_id_maker();
  espnow_log("[espnow] ready purpose=%u chip=%s channel=%u peer=FF:FF:FF:FF:FF:FF",
             (unsigned)ESPNOW_PURPOSE_WATCH, chip.c_str(),
             (unsigned)WiFi.channel());
  return true;
}

static bool espnow_send_kind(uint8_t kind) {
  if (!espnow_ready) { return false; }
  EspNowMeshPacket pkt;
  memset(&pkt, 0, sizeof(pkt));
  pkt.magic = ESPNOW_MAGIC;
  pkt.version = ESPNOW_VERSION;
  pkt.kind = kind;
  pkt.purpose = ESPNOW_PURPOSE_WATCH;
  String chip = chip_id_maker();
  strncpy(pkt.chip_id, chip.c_str(), ESPNOW_CHIP_ID_LEN - 1);
  pkt.origin = 0;              // origin reserved for future multi-hop routing
  pkt.seq = ++espnow_seq;
  pkt.uptime_ms = millis();
  esp_err_t err = esp_now_send(ESPNOW_BROADCAST, (const uint8_t *)&pkt, sizeof(pkt));
  if (err == ESP_ERR_ESPNOW_NOT_FOUND) {
    // Peer table can be lost across a WiFi cycle; put the broadcast peer back.
    if (espnow_add_broadcast_peer()) {
      err = esp_now_send(ESPNOW_BROADCAST, (const uint8_t *)&pkt, sizeof(pkt));
    }
  }
  if (err != ESP_OK) {
    espnow_log("[espnow] tx fail kind=%u err=%d", (unsigned)kind, (int)err);
    if (err == ESP_ERR_ESPNOW_NOT_INIT || err == ESP_ERR_ESPNOW_NOT_FOUND ||
        err == ESP_ERR_ESPNOW_INTERNAL) {
      espnow_teardown("tx error");
    }
    return false;
  }
  espnow_tx = espnow_tx + 1;
  if (kind == ESPNOW_KIND_PING) {
    espnow_log("[espnow] tx ping seq=%u", (unsigned)pkt.seq);
  }
  else {
    espnow_log("[espnow] tx pong seq=%u", (unsigned)pkt.seq);
  }
  return true;
}

// Runs on the loop core: consume the callback's snapshot, log it, and answer a
// ping with a broadcast pong.
static void espnow_handle_rx() {
  bool pending = false;
  EspNowRxSnapshot snap = {};
  portENTER_CRITICAL(&espnow_mux);
  if (espnow_rx_pending) {
    snap = espnow_rx_snap;
    espnow_rx_pending = false;
    pending = true;
  }
  portEXIT_CRITICAL(&espnow_mux);
  if (!pending) { return; }
  char mac[18];
  snprintf(mac, sizeof(mac), "%02X:%02X:%02X:%02X:%02X:%02X",
           snap.mac[0], snap.mac[1], snap.mac[2],
           snap.mac[3], snap.mac[4], snap.mac[5]);
  snap.chip[ESPNOW_CHIP_ID_LEN - 1] = '\0';
  const char *kind = (snap.kind == ESPNOW_KIND_PING) ? "ping" : "pong";
  espnow_log("[espnow] rx %s from=%s chip=%s purpose=%u rssi=%d seq=%u",
             kind, mac, snap.chip, (unsigned)snap.purpose,
             (int)snap.rssi, (unsigned)snap.seq);
  espnow_peer_record(snap.mac, snap.chip, snap.purpose, snap.kind,
                     snap.seq, snap.rssi, millis());
  if (snap.kind == ESPNOW_KIND_PING) {
    espnow_send_kind(ESPNOW_KIND_PONG);
  }
}

void espnow_status() {
  espnow_log("[espnow] status on=%d ready=%d purpose=%u rx_ping=%u rx_pong=%u tx=%u fail=%u last_rssi=%d",
             espnow_on ? 1 : 0, espnow_ready ? 1 : 0,
             (unsigned)ESPNOW_PURPOSE_WATCH,
             (unsigned)espnow_rx_ping, (unsigned)espnow_rx_pong,
             (unsigned)espnow_tx, (unsigned)espnow_tx_fail,
             (int)espnow_last_rssi);
}

void espnow_status_json(JSONVar &g) {
  uint32_t now = millis();
  g["espnow"] = espnow_on ? "on" : "off";
  g["espnow_ready"] = espnow_ready ? 1 : 0;
  JSONVar peers = JSON.parse("[]");
  int count = 0;
  for (int i = 0; i < ESPNOW_PEER_SLOTS; i++) {
    if (espnow_peers[i].seen_ms == 0) { continue; }
    uint32_t age = now - espnow_peers[i].seen_ms;
    if (age > ESPNOW_PEER_LEASE_MS) { continue; }
    JSONVar p;
    p["chip_id"] = String(espnow_peers[i].chip);
    p["purpose"] = (int)espnow_peers[i].purpose;
    p["rssi"] = (int)espnow_peers[i].rssi;
    p["age_ms"] = (unsigned long)age;
    p["seq"] = (unsigned long)espnow_peers[i].seq;
    p["kind"] = (int)espnow_peers[i].kind;
    peers[count++] = p;
  }
  g["espnow_peers"] = peers;
}

void espnow_set_enabled(bool on) {
  espnow_on = on;
  if (!on) {
    if (espnow_ready) { espnow_teardown("off"); }
    espnow_log("%s", "[espnow] off");
    return;
  }
  espnow_log("%s", "[espnow] on");
  if (WiFi.getMode() == WIFI_OFF) {
    espnow_next_retry = millis();
    espnow_log("%s", "[espnow] waiting for WiFi");
  }
  else {
    espnow_try_init();
  }
}

void espnow_send_ping() {
  if (!espnow_on) {
    espnow_log("%s", "[espnow] ping: off");
    return;
  }
  if (WiFi.getMode() == WIFI_OFF) {
    espnow_log("%s", "[espnow] ping: WiFi off");
    return;
  }
  if (!espnow_ready) { espnow_try_init(); }
  if (!espnow_ready) {
    espnow_log("%s", "[espnow] ping: not ready");
    return;
  }
  espnow_send_kind(ESPNOW_KIND_PING);
}

void espnow_setup() {
  espnow_next_retry = millis();
  if (WiFi.getMode() == WIFI_OFF) {
    espnow_log("%s", "[espnow] waiting for WiFi");
    return;
  }
  espnow_try_init();
}

// Cheap per-pass tick: early return until started, periodic broadcast ping.
void espnow_loop() {
  uint32_t now = millis();
  if (!espnow_on) {
    if (espnow_ready) { espnow_teardown("disabled"); }
    return;
  }
  if (WiFi.getMode() == WIFI_OFF) {
    if (espnow_ready) { espnow_teardown("wifi off"); }
    if ((int32_t)(now - espnow_next_retry) >= 0) {
      espnow_next_retry = now + ESPNOW_INIT_RETRY_MS;
    }
    return;
  }
  if (!espnow_ready) {
    if ((int32_t)(now - espnow_next_retry) >= 0) { espnow_try_init(); }
    return;
  }
  espnow_handle_rx();
  if (now - espnow_last_ping >= ESPNOW_PING_INTERVAL_MS) {
    espnow_last_ping = now;
    espnow_send_kind(ESPNOW_KIND_PING);
  }
}
