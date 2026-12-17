void setBrightness(uint8_t value)
{
  static uint8_t level = 0;
  static uint8_t steps = 16;
  currentBrightness = value;
  if (value != 0) {
    lastBrightness = value;
  }
  if (value == 0) {
    digitalWrite(BOARD_BL_PIN, 0);
    delay(3);
    level = 0;
    return;
  }
  if (level == 0) {
    digitalWrite(BOARD_BL_PIN, 1);
    level = steps;
    delayMicroseconds(30);
  }
  int from = steps - level;
  int to = steps - value;
  int num = (steps + to - from) % steps;
  for (int i = 0; i < num; i++) {
    digitalWrite(BOARD_BL_PIN, 0);
    digitalWrite(BOARD_BL_PIN, 1);
  }
  level = value;
}

static void disp_flush(lv_display_t *disp, const lv_area_t *area, uint8_t *px_map)
{
  uint32_t w = ( area->x2 - area->x1 + 1 );
  uint32_t h = ( area->y2 - area->y1 + 1 );
  if ( xSemaphoreTake( xSemaphore, portMAX_DELAY ) == pdTRUE ) {
    uint32_t t0 = micros();
    tft.startWrite();
    tft.setAddrWindow( area->x1, area->y1, w, h );
    tft.pushColors( ( uint16_t * )px_map, w * h, false );
    tft.endWrite();
    dispFlushUs += micros() - t0;
    dispFlushPx += w * h;
    lv_display_flush_ready( disp );
    xSemaphoreGive( xSemaphore );
  }
}

static bool getTouch(int16_t &x, int16_t &y)
{
  uint8_t rotation = tft.getRotation();
  if (!touch->read()) {
    return false;
  }
  TP_Point t = touch->getPoint(0);
  switch (rotation) {
    case 1:
      x = t.y;
      y = tft.height() - t.x;
      break;
    case 2:
      x = tft.width() - t.x;
      y = tft.height() - t.y;
      break;
    case 3:
      x = tft.width() - t.y;
      y = t.x;
      break;
    case 0:
    default:
      x = t.x;
      y = t.y;
  }
  // Serial.printf("R:%d X:%d Y:%d\n", rotation, x, y);
  // What the panel reported versus where LVGL will be told it happened, in case
  // a tap lands somewhere unexpected. Rate limited, only while a touch is held.
  static uint32_t lastTouchProbe = 0;
  if (millis() - lastTouchProbe > 700) {
    lastTouchProbe = millis();
    deckLog("[deck] touch raw %d,%d rot %d -> %d,%d", t.x, t.y, (int)rotation, x, y);
  }
  buttonMillis = millis();

  return true;
}

static void mouse_read(lv_indev_t *indev, lv_indev_data_t *data)
{
  // Serial.println("mouse read");
  static  int16_t last_x;
  static int16_t last_y;
  bool left_button_down = false;
  const uint8_t dir_pins[5] = {1, 2, 3, 15, 0
                              };
  static bool last_dir[5];
  uint8_t pos = 10;
  for (int i = 0; i < 5; i++) {
    bool dir = digitalRead(dir_pins[i]);
    if (dir != last_dir[i]) {
      last_dir[i] = dir;
    }
  }
  // Serial.printf("indev:X:%04d  Y:%04d \n", last_x, last_y);
  /*Store the collected data*/
  data->point.x = last_x;
  data->point.y = last_y;
  data->state = left_button_down ? LV_INDEV_STATE_PRESSED : LV_INDEV_STATE_RELEASED;

}
/*Read the touchpad*/
static void touchpad_read( lv_indev_t *indev_driver, lv_indev_data_t *data )
{
  // A tap that woke the deck was read by the sleep poll (getTouch also syncs the
  // controller); hand that one to LVGL so the waking tap is not swallowed.
  if (deck_wake_touch_pending) {
    deck_wake_touch_pending = false;
    data->state = LV_INDEV_STATE_PR;
    data->point.x = deck_wake_touch_x;
    data->point.y = deck_wake_touch_y;
    return;
  }
  // Touch drives LVGL in every room. The room-specific handling that reads the
  // panel directly (the typewriter's websocket mouse, the room's button replay)
  // stays where it is in loop().
  // getTouch() takes references: writing into locals and never putting them
  // back left data->point at whatever LVGL had last, so every tap was a press
  // in the wrong place.
  int16_t x = data->point.x;
  int16_t y = data->point.y;
  data->state = getTouch(x, y) ? LV_INDEV_STATE_PR : LV_INDEV_STATE_REL;
  data->point.x = x;
  data->point.y = y;
}

void scanDevices(TwoWire * w)
{
  uint8_t err, addr;
  int nDevices = 0;
  uint32_t start = 0;
  for (addr = 1; addr < 127; addr++) {
    start = millis();
    w->beginTransmission(addr); delay(2);
    err = w->endTransmission();
    if (err == 0) {
      nDevices++;
      // Serial.print("I2C device found at address 0x");
      if (addr < 16) {
        // Serial.print("0");
      }
      //Serial.print(addr, HEX);
      //Serial.println(" !");

      if (addr == GT911_SLAVE_ADDRESS2) {
        touchAddress = GT911_SLAVE_ADDRESS2;
        // Serial.println("Find GT911 Drv Slave address: 0x14");
      } else if (addr == GT911_SLAVE_ADDRESS1) {
        touchAddress = GT911_SLAVE_ADDRESS1;
        //  Serial.println("Find GT911 Drv Slave address: 0x5D");
      }
    } else if (err == 4) {
      //Serial.print("Unknow error at address 0x");
      if (addr < 16) {
        //Serial.print("0");
      }
      //   Serial.println(addr, HEX);
    }
  }
  if (nDevices == 0) {
    //  Serial.println("No I2C devices found\n");
  }
}


// The bottom row belongs to the screen that was just built, so a rebuild has to
// say the pointers went with it before button_writer() may run again.
static void deck_nav_row_reset() {
  btn1 = btn2 = btn3 = btn4 = btn5 = btn6 = nullptr;
}

void button_writer() {
  // Built once per screen. The room's touch branch used to call this on every
  // touch (and display_exit() before it), adding six buttons and six labels
  // each time: a finger held on the panel leaked thousands of widgets, the
  // redraw slowed with each one, and the deck froze and then crashed.
  if (btn1) { return; }
  btn1 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn1, touch_button1, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn1, 10, 200 );
  lv_obj_set_size(btn1, 40, 40 );
  lv_obj_set_style_bg_color(btn1, lv_color_hex(0xde2716), LV_PART_MAIN);

  lv_obj_t *l1;
  lv_color_t t1;
  t1 = lv_color_make(0, 0, 0);
  lv_obj_set_style_text_color(btn1, t1, LV_PART_MAIN);
  l1 = lv_label_create(btn1);
  lv_label_set_text(l1, "Rom");
  lv_obj_center(l1);


  btn2 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn2, touch_button2, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn2, 60, 200 );
  lv_obj_set_size(btn2, 40, 40 );
  lv_obj_set_style_bg_color(btn2, lv_color_hex(0xffca38), LV_PART_MAIN);

  lv_obj_t *l2;
  lv_color_t t2;
  t2 = lv_color_make(0, 0, 0);
  lv_obj_set_style_text_color(btn2, t2, LV_PART_MAIN);
  l2 = lv_label_create(btn2);
  lv_label_set_text(l2, "Clk");
  lv_obj_center(l2);

  btn3 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn3, touch_button3, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn3, 110, 200 );
  lv_obj_set_size(btn3, 40, 40 );
  lv_obj_set_style_bg_color(btn3, lv_color_hex(0xfa3ced), LV_PART_MAIN);

  lv_obj_t *l3;
  lv_color_t t3;
  t3 = lv_color_make(0, 0, 0);
  lv_obj_set_style_text_color(btn3, t3, LV_PART_MAIN);
  l3 = lv_label_create(btn3);
  lv_label_set_text(l3, "Set");
  lv_obj_center(l3);

  btn4 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn4, touch_button4, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn4, 160, 200 );
  lv_obj_set_size(btn4, 40, 40 );
  lv_obj_set_style_bg_color(btn4, lv_color_hex(0xba3c2d), LV_PART_MAIN);

  lv_obj_t *l4;
  lv_color_t t4;
  t4 = lv_color_make(0, 0, 0);
  lv_obj_set_style_text_color(btn4, t4, LV_PART_MAIN);
  l4 = lv_label_create(btn4);
  lv_label_set_text(l4, "Cht");
  lv_obj_center(l4);

  btn5 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn5, touch_button5, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn5, 210, 200 );
  lv_obj_set_size(btn5, 40, 40 );
  lv_obj_set_style_bg_color(btn5, lv_color_hex(0xca1c2d), LV_PART_MAIN);

  lv_obj_t *l5;
  lv_color_t t5;
  t5 = lv_color_make(0, 0, 0);
  lv_obj_set_style_text_color(btn5, t5, LV_PART_MAIN);
  l5 = lv_label_create(btn5);
  lv_label_set_text(l5, "Pen");
  lv_obj_center(l5);

  btn6 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(btn6, touch_button6, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(btn6, 260, 200 );
  lv_obj_set_size(btn6, 40, 40 );
  lv_obj_set_style_bg_color(btn6, lv_color_hex(0x1aacfd), LV_PART_MAIN);

  lv_obj_t *l6;
  lv_color_t t6;
  t6 = lv_color_make(0, 0, 0);
  lv_obj_set_style_text_color(btn6, t6, LV_PART_MAIN);
  l6 = lv_label_create(btn6);
  lv_label_set_text(l6, "Net");
  lv_obj_center(l6);
}

void call_the_president(const char *why) {
  //  Serial.println("dans presidente");
  //  Serial.println(before_me);
  //  Serial.println("copy");
  JSONVar result;
  Serial.print("bb: " );
  Serial.println(buttoned_before);
  if (!buttoned_before && homebaseIP != "") {
    if (deviceConnected) {
      // the bridge is up: the phone fetches the room and pushes it back, so
      // this works anywhere the phone is, and it does not block the ui
      JSONVar req = JSON.parse("{}");
      req["type"] = "room_request";
      req["chip_id"] = chip_id_maker();
      req["edt"] = "teletype";
      req["room"] = room;
      ble_send(req);
      deckLog("[bt] room requested (%s)", why);
    }
    else {
      // The room fetch is a TLS round trip - seconds on a slow or absent house -
      // and this runs from the room's entry point (a roller turn, a tap, a Now
      // Me) with the person looking at the panel. Core 0 fetches it; loop()
      // adopts the body and redraws when it lands.
      if (!deck_net_room_fetch(false)) {
        deckLog("%s", "[room] fetch already in flight");
      }
    }
  }
  else {
    //  Serial.print("running first timer");
  }
  if (jw_room == "room") {
    // remote_room();
  }

  //Serial.println(before_me);
}

void presidents_title() {
  tft.setTextFont(4);

  tft.setTextColor(TFT_YELLOW, TFT_BLACK);
  tft.drawString(computer_name, 10, 2);
  tft.setTextFont(2);

  tft.drawString(homebaseIP, 180, 2);
}

// A room button's face: the app's own colour, white label, and - when its toggle
// is on - a thick yellow ring. The ring replaced a full yellow fill, so the
// app's colour stays visible.
static void deck_button_face(lv_obj_t *b, JSONVar face) {
  if (!b) { return; }
  lv_obj_set_style_bg_color(b, lv_color_make(face["rgb"][0], face["rgb"][1], face["rgb"][2]), LV_PART_MAIN);
  lv_obj_set_style_text_color(b, lv_color_make(255, 255, 255), LV_PART_MAIN);
  int tog = face["toggle"];
  lv_obj_set_style_border_width(b, tog == 1 ? 5 : 0, LV_PART_MAIN);
  lv_obj_set_style_border_color(b, lv_color_make(255, 255, 0), LV_PART_MAIN);
}

// The parts of the page the eight faces do not cover and that a push cannot
// update on its own: the authorization row (an entry count and which entry is
// current), the mouse toggle, and the page and room count the faces belong to.
// A push that moves any of these rebuilds; the title and the pending-action LED
// are updated in place instead.
static uint32_t room_meta_sig() {
  String s;
  s.reserve(64);
  s += String(auth_count);
  s += '|'; s += String(auth_watch);
  s += '|'; s += mouse_move_relative;
  s += '|'; s += String(room_count);
  s += '|'; s += String(room);
  return deck_hash(s);
}

// The screen no longer holds the room these point into: another room's widgets
// were built over it, or it was wiped. The next push has to build, not repaint.
static void room_drawn_forget() {
  roomDrawnPage = 0;
  roomDrawnCount = 0;
  roomDrawnMeta = 0;
  room_meta_led = nullptr;
  room_meta_label = nullptr;
}

// The chrome around the eight faces: the computer name in the title, the LED and
// its pending-action count. Both are set from state the push may have moved, and
// neither needs new widgets.
static void room_meta_update(JSONVar &result) {
  const char *computer = (const char *)result["__specs"]["computer"];
  if (computer) { computer_name = computer; }
  int pending = (int)wigi.length();
  if (room_meta_led) {
    if (pending > 0) { lv_led_on(room_meta_led); } else { lv_led_off(room_meta_led); }
  }
  if (room_meta_label) {
    if (pending > 0) {
      char wil[4];
      itoa(pending, wil, 10);
      lv_label_set_text(room_meta_label, wil);
    }
    else {
      lv_label_set_text(room_meta_label, "0");
    }
  }
  presidents_title();
}

// A changed room push is usually the same page with different colours and rings
// (a toggle somewhere in the house, a running appointment). Applying that to the
// widgets already on screen costs the parse and eight face updates; rebuilding
// costs ~40 widget creations plus a full-screen repaint (210-235 ms measured).
// Anything the page cannot show in place - a turn of the roller, a renamed
// button, a different count - says false and the caller builds the room.
static bool room_apply_in_place(JSONVar &result) {
  if (!roomDrawnCount || roomDrawnPage != room || roomDrawnCount != room_count) {
    roomRefuse = "page";
    return false;
  }
  if (room < 1 || room > room_count) {
    roomRefuse = "page range";
    return false;
  }
  if (roomDrawnMeta != room_meta_sig()) {
    roomRefuse = "chrome";
    return false;
  }
  // The page is paged by the global room_count, not by the payload's copy of
  // it (the two disagree here: the payload says the house has more rooms than
  // this deck's spec does), so the guard above is the only count that matters.
  // The builder keeps slot 1 of the page at room_button_obj[base + 1], so the
  // pointer for payload key "b<sb + i>" is room_button_obj[sb + i].
  int sb = ((room - 1) * 8) + 1;
  for (int i = 0; i < 8; i++) {
    lv_obj_t *b = room_button_obj[sb + i];
    if (!b) {
      roomRefuse = "button";
      return false;
    }
    lv_obj_t *l = lv_obj_get_child(b, 0);
    const char *drawn = l ? lv_label_get_text(l) : nullptr;
    const char *want = (const char *)result["b" + String(sb + i)]["shorthand_name"];
    if (!drawn || !want || strcmp(drawn, want) != 0) {
      roomRefuse = "labels";
      return false;
    }
  }
  for (int i = 0; i < 8; i++) {
    deck_button_face(room_button_obj[sb + i], result["b" + String(sb + i)]);
  }
  room_meta_update(result);
  roomRefuse = "";
  return true;
}

// The payload on screen has just changed: apply it without new widgets when it
// is the same page, else build the room. The parsed tree is scoped so a rebuild
// does not hold two of them at once. Returns true when only faces moved.
static bool room_redraw_for_push() {
  bool inplace = false;
  {
    JSONVar next = JSON.parse(before_me);
    inplace = room_apply_in_place(next);
  }
  if (!inplace) {
    presidents_buttons();
    remote_writer();
    presidents_title();
  }
  return inplace;
}

// "JAWNROOM [key] [0|1]": flip a button's toggle in the payload on screen and
// draw it the way a push would, so the faces path can be exercised from the
// bench with no phone in the room. With no arguments it flips b1. With one it
// flips that button; with two it sets the state it is given.
static void serialRoomFlip(String args) {
  if (!buttoned_before || before_me.length() < 2) {
    Serial.println("JAWNROOM ERR no room on screen");
    return;
  }
  args.trim();
  int key = 1, tog = -1;
  int sp = args.indexOf(' ');
  if (sp > 0) {
    key = args.substring(0, sp).toInt();
    tog = args.substring(sp + 1).toInt();
  }
  else if (args.length()) {
    key = args.toInt();
  }
  if (key < 1 || key >= ROOM_BUTTON_SLOTS) { Serial.println("JAWNROOM ERR key"); return; }
  JSONVar bm = JSON.parse(before_me);
  String k = "b" + String(key);
  if (!bm.hasOwnProperty(k)) { Serial.println("JAWNROOM ERR no such button"); return; }
  int cur = bm[k]["toggle"];
  if (tog < 0) { tog = cur ? 0 : 1; }
  bm[k]["toggle"] = tog;
  before_me = JSON.stringify(bm);
  // the payload now describes what the screen should show, so a later push of
  // the old room is a change to draw, not one to dedupe
  roomPayloadHash = deck_hash(before_me);
  uint32_t t0 = micros();
  bool inplace = room_redraw_for_push();
  room_dirty = false;
  if (inplace) {
    Serial.printf("JAWNROOM b%d=%d faces %u us\n", key, tog, (unsigned)(micros() - t0));
  }
  else {
    Serial.printf("JAWNROOM b%d=%d rebuild %u us (%s)\n", key, tog, (unsigned)(micros() - t0), roomRefuse);
  }
}

static void deck_button_face_from_before(int key) {
  lv_obj_t *b = (key > 0 && key < ROOM_BUTTON_SLOTS) ? room_button_obj[key] : nullptr;
  if (!b) { return; }
  JSONVar bm = JSON.parse(before_me);
  JSONVar face = bm["b" + String(key)];
  deck_button_face(b, face);
}

// The widget a flash is painting right now. It is file scope so a room rebuild -
// which deletes every button - can forget it before the widgets go; painting a
// freed object was a crash, not just a wasted frame.
static int painted_key = 0;
static lv_obj_t *painted_obj = nullptr;
static bool painted = false;

static void button_feedback_forget() {
  painted = false;
  painted_key = 0;
  painted_obj = nullptr;
}

// The press's answer arrives in jawn_loop(); a flash paints over the button for
// two seconds, then the normal face (yellow ring included) comes back.
static void button_feedback_tick() {
  uint32_t now = millis();
  bool live = (button_flash_until != 0 && (int32_t)(now - button_flash_until) < 0);
  if (live) {
    int key = button_flash_key;
    lv_obj_t *b = (key > 0 && key < ROOM_BUTTON_SLOTS) ? room_button_obj[key] : nullptr;
    if (b && (!painted || key != painted_key || b != painted_obj)) {
      lv_obj_set_style_bg_color(b, lv_color_hex(button_flash_colour), LV_PART_MAIN);
      lv_obj_set_style_text_color(b, lv_color_make(255, 255, 255), LV_PART_MAIN);
      painted_key = key;
      painted_obj = b;
      painted = true;
    }
    return;
  }
  if (!painted) {
    if (button_face_dirty) {
      deck_button_face_from_before(button_face_key);
      button_face_dirty = false;
    }
    return;
  }
  deck_button_face_from_before(painted_key);
  if (button_face_dirty && button_face_key != painted_key) {
    deck_button_face_from_before(button_face_key);
  }
  button_face_dirty = false;
  painted = false;
  painted_key = 0;
  painted_obj = nullptr;
  button_flash_until = 0;
}

// A press result carries its relay outcome; a named command that did not land,
// or an every-machine command that missed a machine, flashes red; an
// every-machine command that reached all of them flashes green.
static void button_flash_from_result(int key, JSONVar result) {
  if (!result.hasOwnProperty("relay_ok")) { return; }
  int ok = (int)result["relay_ok"];
  int all = result.hasOwnProperty("relay_all") ? (int)result["relay_all"] : 0;
  if (!ok || all) {
    button_flash_key = key;
    button_flash_colour = ok ? 0x27de16 : 0xde2716;
    button_flash_until = millis() + 2000;
  }
}

void presidents_buttons() {
  JSONVar result;
  // the eight faces about to be created belong to this page, not the last one
  room_drawn_forget();
  // Every room and every toggle pushed by the bridge lands here. Throw the
  // previous set away first: without this each push stacked another ten widgets
  // on the screen, so the redraw grew with every button pressed elsewhere until
  // the deck froze and ran out of memory. A flash still on screen holds a widget
  // pointer, so it is forgotten before those widgets are deleted.
  loraSignalForget();
  button_feedback_forget();
  lv_obj_clean(lv_scr_act());
  for (int i = 0; i < ROOM_BUTTON_SLOTS; i++) { room_button_obj[i] = nullptr; }
  deck_nav_row_reset();
  button_writer();   // the room's bottom row: Rom / Clk / Set / Cht / Pen / Net
  lv_obj_t * led1  = lv_led_create(lv_scr_act());
  lv_obj_set_pos(led1, 90, 160 );
  lv_led_set_color(led1, lv_palette_main(LV_PALETTE_RED));
  lv_obj_t * led2  = lv_label_create(lv_scr_act());
  lv_obj_set_pos(led2, 120, 160 );
  lv_obj_set_style_text_color(led2, lv_palette_main(LV_PALETTE_GREEN), LV_PART_MAIN);
  lv_led_off(led1);
  // a push that only moves the pending-action count updates these two
  room_meta_led = led1;
  room_meta_label = led2;
  if (!buttoned_before) {
    tft.drawString("Ne pas Presidente", 80, 80);
    lv_led_off(led1);
    return;
  }
  else {
    result = JSON.parse(before_me);
  }
  if (wigi.length() > 0) {
    lv_led_on(led1);
    int wl = wigi.length();
    char wil[4];
    itoa( wl, wil, 10 );
    lv_label_set_text(led2, wil);
  } 
  else {
    lv_label_set_text(led2, "0");
  }

  // one short line, not the whole room document: this runs on every redraw, and
  // dumping a 4.7 KB payload through the CDC from here was a real stall
  deckLog("[room] draw room=%d count=%d buttons=%d", room, room_count, (int)buttoned_before);
  if (room > room_count) { room = 1; }  

  int sb = ((room - 1) * 8) + 1;
  computer_name = (const char *)result["__specs"]["computer"];
  //Serial.println(room);
  //Serial.println(sb);
  lv_obj_t * b1 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b1, mb1, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b1, 10, 20 );
  lv_obj_set_size(b1, 60, 60 );
  lv_color_t c1;
  lv_color_t t1;
  int tog1 = result["b" + String(sb)]["toggle"];

  if (tog1 == 1) {
    t1 = lv_color_make(0, 0, 0);
    c1 = lv_color_make(255, 255, 0);
  }
  else {
    c1 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t1 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_text_color(b1, t1, LV_PART_MAIN);
  lv_obj_set_style_bg_color(b1, c1, LV_PART_MAIN);
  lv_obj_t *l1;
  l1 = lv_label_create(b1);
  lv_label_set_text(l1, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l1, LV_LABEL_LONG_WRAP);
  lv_obj_center(l1);

  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b1_toggle);
  lv_obj_t * b2 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b2, mb2, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b2, 90, 20 );
  lv_obj_set_size(b2, 60, 60 );
  lv_color_t c2;
  lv_color_t t2;
  int tog2 = result["b" + String(sb)]["toggle"];

  if (tog2 == 1) {
    t2 = lv_color_make(0, 0, 0);
    c2 = lv_color_make(255, 255, 0);
  }
  else {
    c2 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t2 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_bg_color(b2, c2, LV_PART_MAIN);
  lv_obj_set_style_text_color(b2, t2, LV_PART_MAIN);
  lv_obj_t *l2;
  l2 = lv_label_create(b2);
  lv_label_set_text(l2, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l2, LV_LABEL_LONG_WRAP);

  lv_obj_center(l2);

  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b2_toggle);
  lv_obj_t * b3 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b3, mb3, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b3, 170, 20 );
  lv_obj_set_size(b3, 60, 60 );
  lv_color_t c3;
  lv_color_t t3;
  int tog3 = result["b" + String(sb)]["toggle"];

  if (tog3 == 1) {
    t3 = lv_color_make(0, 0, 0);
    c3 = lv_color_make(255, 255, 0);
  }
  else {
    c3 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t3 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_text_color(b3, t3, LV_PART_MAIN);
  lv_obj_set_style_bg_color(b3, c3, LV_PART_MAIN);
  lv_obj_t *l3;
  l3 = lv_label_create(b3);
  lv_label_set_text(l3, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l3, LV_LABEL_LONG_WRAP);
  lv_obj_center(l3);

  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b3_toggle);
  lv_obj_t * b4 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b4, mb4, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b4, 250, 20 );
  lv_obj_set_size(b4, 60, 60 );
  lv_color_t c4;
  lv_color_t t4;
  int tog4 = result["b" + String(sb)]["toggle"];

  if (tog4 == 1) {
    t4 = lv_color_make(0, 0, 0);
    c4 = lv_color_make(255, 255, 0);
  }
  else {
    c4 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t4 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_text_color(b4, t4, LV_PART_MAIN);
  lv_obj_set_style_bg_color(b4, c4, LV_PART_MAIN);
  lv_obj_t *l4;
  l4 = lv_label_create(b4);
  lv_label_set_text(l4, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l4, LV_LABEL_LONG_WRAP);
  lv_obj_center(l4);

  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b4_toggle);
  lv_obj_t * b5 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b5, mb5, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b5, 10, 90 );
  lv_obj_set_size(b5, 60, 60 );
  lv_color_t c5;
  lv_color_t t5;
  int tog5 = result["b" + String(sb)]["toggle"];

  if (tog5 == 1) {
    t5 = lv_color_make(0, 0, 0);
    c5 = lv_color_make(255, 255, 0);
  }
  else {
    t5 = lv_color_make(255, 255, 255);
    c5 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
  }
  lv_obj_set_style_text_color(b5, t5, LV_PART_MAIN);
  lv_obj_set_style_bg_color(b5, c5, LV_PART_MAIN);
  lv_obj_t *l5;
  l5 = lv_label_create(b5);
  lv_label_set_text(l5, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l5, LV_LABEL_LONG_WRAP);
  lv_obj_center(l5);

  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b5_toggle);
  //Serial.println("b" + String(sb));
  lv_obj_t * b6 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b6, mb6, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b6, 90, 90 );
  lv_obj_set_size(b6, 60, 60 );
  lv_color_t c6;
  lv_color_t t6;
  //Serial.println(result["b" + String(sb)]["toggle"]);
  int tog6 = result["b" + String(sb)]["toggle"];
  if (tog6 == 1) {
    c6 = lv_color_make(255, 255, 0);
    t6 = lv_color_make(0, 0, 0);
  }
  else {
    c6 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t6 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_bg_color(b6, c6, LV_PART_MAIN);
  lv_obj_set_style_text_color(b6, t6, LV_PART_MAIN);

  lv_obj_t *l6;
  l6 = lv_label_create(b6);
  lv_label_set_text(l6, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l6, LV_LABEL_LONG_WRAP);
  lv_obj_center(l6);


  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b6_toggle);
  //Serial.println("b" + String(sb));
  lv_obj_t * b7 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b7, mb7, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b7, 170, 90 );
  lv_obj_set_size(b7, 60, 60 );
  lv_color_t c7;
  lv_color_t t7;
  //Serial.println(result["b" + String(sb)]["toggle"]);
  int tog7 = result["b" + String(sb)]["toggle"];
  if (tog7 == 1) {
    c7 = lv_color_make(255, 255, 0);
    t7 = lv_color_make(0, 0, 0);
  }
  else {
    c7 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t7 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_bg_color(b7, c7, LV_PART_MAIN);
  lv_obj_set_style_text_color(b7, t7, LV_PART_MAIN);

  lv_obj_t *l7;
  l7 = lv_label_create(b7);
  lv_label_set_long_mode(l7, LV_LABEL_LONG_WRAP);
  lv_label_set_text(l7, result["b" + String(sb)]["shorthand_name"]);
  lv_obj_center(l7);


  sb = sb + 1;
  //Serial.println(sb + ' toggle:' + b8_toggle);
  //Serial.println("b" + String(sb));
  lv_obj_t * b8 = lv_btn_create(lv_scr_act());
  lv_obj_add_event_cb(b8, mb8, LV_EVENT_CLICKED, NULL);
  lv_obj_set_pos(b8, 250, 90 );
  lv_obj_set_size(b8, 60, 60 );
  lv_color_t c8;
  lv_color_t t8;
  //Serial.println(result["b" + String(sb)]["toggle"]);
  int tog8 = result["b" + String(sb)]["toggle"];
  if (tog8 == 1) {
    c8 = lv_color_make(255, 255, 0);
    t8 = lv_color_make(0, 0, 0);
  }
  else {
    c8 = lv_color_make(result["b" + String(sb)]["rgb"][0], result["b" + String(sb)]["rgb"][1], result["b" + String(sb)]["rgb"][2]);
    t8 = lv_color_make(255, 255, 255);
  }
  lv_obj_set_style_bg_color(b8, c8, LV_PART_MAIN);
  lv_obj_set_style_text_color(b8, t8, LV_PART_MAIN);

  lv_obj_t *l8;
  l8 = lv_label_create(b8);
  lv_label_set_text(l8, result["b" + String(sb)]["shorthand_name"]);
  lv_label_set_long_mode(l8, LV_LABEL_LONG_WRAP);
  lv_obj_center(l8);
  // The yellow ring, not a yellow fill, marks a running toggle; keep the widget
  // pointers so a press result can paint its button. This runs after the inline
  // faces above so it wins even where the old fill was set.
  int base = ((room - 1) * 8);
  room_button_obj[base + 1] = b1; deck_button_face(b1, result["b" + String(base + 1)]);
  room_button_obj[base + 2] = b2; deck_button_face(b2, result["b" + String(base + 2)]);
  room_button_obj[base + 3] = b3; deck_button_face(b3, result["b" + String(base + 3)]);
  room_button_obj[base + 4] = b4; deck_button_face(b4, result["b" + String(base + 4)]);
  room_button_obj[base + 5] = b5; deck_button_face(b5, result["b" + String(base + 5)]);
  room_button_obj[base + 6] = b6; deck_button_face(b6, result["b" + String(base + 6)]);
  room_button_obj[base + 7] = b7; deck_button_face(b7, result["b" + String(base + 7)]);
  room_button_obj[base + 8] = b8; deck_button_face(b8, result["b" + String(base + 8)]);
  // The page is on screen: a push that changes only faces can now be applied
  // to these widgets instead of building the room again.
  roomDrawnPage = room;
  roomDrawnCount = room_count;
  roomDrawnMeta = room_meta_sig();
  // No lv_task_handler() here: loop() renders right after, and end-of-frame
  // rendering from a click handler (when_i_get_in) re-entered LVGL, which is
  // not reentrant.
}

static void touch_button1(lv_event_t *e) {
  if (jw_room == "room") {
    if (room == room_count) {
      room = 1;
    }
    else {
      room++;
    }
  }
  remote_room();
}

void remote_room() {
  jw_room = "room";
  uint32_t b0 = micros();
  display_exit();
  call_the_president("remote_room");
  presidents_buttons();
  remote_writer();
  presidents_title();
  roomBuildUs = micros() - b0;
  // this pass built the room from before_me: nothing is owed to the wake
  room_dirty = false;
}

// A room the core-0 worker fetched has landed. Adopt the body and redraw only
// when the room is still the one on screen: a result from before the person
// turned the roller (or before a Now Me moved to another house) is stale.
static void deck_room_payload_apply(const String &body, bool now_me) {
  before_me = body;
  buttoned_before = true;
  roomPayloadHash = deck_hash(body);
  room_dirty = false;
  deckLog("[room] fetched over wifi (%u bytes)", (unsigned)body.length());
  if (now_me) {
    // The /now_me route cannot do this itself: the payload is what names the
    // house, and it only exists now. It is the same call loop() used to make
    // after its blocking fetch.
    authorization_pusher(before_me);
  }
  if (jw_room == "room" && troom != "typewriter") {
    // The typewriter overlay shares the room; rebuilding would delete the
    // keyboard under the person's fingers, so the body waits for the next draw.
    // A Now Me has already rebuilt through authorization_pusher; a plain fetch
    // (a roller turn, a missed push) is usually the same page again, so it goes
    // through the faces path first.
    if (now_me || !room_redraw_for_push()) {
      presidents_buttons();
      remote_writer();
      presidents_title();
    }
  }
}
void when_i_get_in(JSONVar wigi_item, String url) {
  
  int l = wigi.length();
  if (l < 0) {
    l = 0;
  }
  long timestamp = rtc.getLocalEpoch() - rtc.offset;  
  wigi_item["timestamp"] = timestamp;
  int room = wigi_item["room"];
  int button = wigi_item["button"];
  
  JSONVar bm = JSON.parse(before_me);
  
  int rooming = (((room - 1 ) * room_max) + button);
  String roomings = String(rooming);
  JSONVar buttonski = bm["b" + roomings];
  String bs = JSON.stringify(buttonski);
  
  String movement = (const char *)buttonski["movement"];
  int toggle = buttonski["toggle"];
  
  if (movement == "start") {
    if (toggle == 1) {
      bm["b" + roomings]["toggle"] = 0;
    }
    else {
      bm["b" + roomings]["toggle"] = 1;
    }
    before_me = JSON.stringify(bm);
    // Repaint this one button, do not rebuild the room: this runs from a button's
    // click handler, and a rebuild deletes the widget whose event is on the stack.
    lv_obj_t *b = (rooming > 0 && rooming < ROOM_BUTTON_SLOTS) ? room_button_obj[rooming] : nullptr;
    if (b) { deck_button_face(b, bm["b" + roomings]); }
  }

  if (ble_link_ready()) {
    // a local envelope: the bridge relays it, no network needed on this side.
    // Chunked to the link's MTU: a tap is ~450 bytes and a 20-byte notify drops it.
    JSONVar envelope = JSON.parse("{}");
    envelope["type"] = "button";
    envelope["payload"] = wigi_item;
    url = url_maker(url);
    envelope["url"] = url;
    String payload = JSON.stringify(envelope);
    deckLog("[bt] tap sent (%u bytes)", payload.length());
    ble_notify_payload(payload);
  } else {
    wigi[l] = wigi_item;
  }
}

// Hand a button tap to the phone bridge when it is up: the homebase fetches the
// same url the tap would have, but the deck does not block the UI on a 1-2 s TLS
// round trip, so a press lands at once. Returns true when it went over BLE, so
// the caller skips https_request().
static bool tap_over_ble(int which, int toggle, const String &url) {
  if (!ble_link_ready()) {
    return false;
  }
  JSONVar updater;
  updater["room"] = room;
  updater["button"] = which;
  updater["toggle"] = toggle;
  when_i_get_in(updater, url);
  return true;
}

// Taps made while no central was attached sit in wigi until the webapp's WIGI
// button collects them; when a central comes back, hand the fresh ones over
// over BLE so a momentary drop does not strand them. Anything older than five
// minutes stays in the queue for the webapp to pull.
void ble_flush_wigi() {
  int l = wigi.length();
  if (l <= 0) {
    return;
  }
  // the link must be up AND subscribed, or these notifies are dropped too
  if (!ble_link_ready()) {
    return;
  }
  if (homebaseIP.length() == 0 || authorization.length() == 0) {
    return;
  }
  long now = rtc.getLocalEpoch() - rtc.offset;
  JSONVar remainder = JSON.parse("[]");
  int keep = 0;
  for (int i = 0; i < l; i++) {
    JSONVar item = wigi[i];
    if (!item.hasOwnProperty("room") || !item.hasOwnProperty("button")) {
      continue;
    }
    long ts = item["timestamp"];
    if (now - ts > 300) {
      remainder[keep] = item;
      keep++;
      continue;
    }
    int room_n = item["room"];
    int button_n = item["button"];
    int toggle_n = item["toggle"];
    String url = "https://" + homebaseIP +
      "/watch/button?room=" + room_n +
      "&button=" + button_n +
      "&toggle=" + toggle_n;
    JSONVar envelope = JSON.parse("{}");
    envelope["type"] = "button";
    envelope["payload"] = item;
    envelope["url"] = url_maker(url);
    String payload = JSON.stringify(envelope);
    ble_notify_payload(payload);
    deckLog("[bt] flushed a queued tap");
    delay(50);
  }
  wigi = remainder;
}

