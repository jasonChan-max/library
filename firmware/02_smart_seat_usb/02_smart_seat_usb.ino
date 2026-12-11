#include <ArduinoJson.h>
#include <TM1637Display.h>
#include <cstring>

constexpr int BUTTON_PIN = 3;
constexpr int DISPLAY_CLK = 4;
constexpr int DISPLAY_DIO = 5;
constexpr uint32_t LONG_PRESS_MS = 2000;

TM1637Display display(DISPLAY_CLK, DISPLAY_DIO);
enum class SeatStatus { Unknown, Available, Occupied, Away };
SeatStatus status = SeatStatus::Unknown;

bool seatReady = false;
bool showExpired = false;
uint32_t lastHello = 0;
uint32_t lastPing = 0;
uint32_t lastReply = 0;
uint32_t countdownSample = 0;
uint32_t remainingAtSample = 0;

bool idleLevel = HIGH;
bool rawPressed = false;
bool stablePressed = false;
bool longHandled = false;
uint32_t lastRawChange = 0;
uint32_t pressBegan = 0;
uint32_t lastDraw = 0;

void sendFrame(const char* frame) { Serial.println(frame); }

void sendHello() {
  lastHello = millis();
  sendFrame(
      "{\"type\":\"hello\",\"role\":\"device\",\"clientId\":\"TM1637-A01\","
      "\"seatId\":\"A01\",\"fw\":\"tm1637-usb-1\","
      "\"caps\":{\"compactSnapshot\":true}}");
}

void applySeat(JsonObjectConst seat, int64_t serverNow) {
  if (strcmp(seat["seatId"] | "", "A01") != 0) return;

  const char* next = seat["status"] | "";
  if (strcmp(next, "away") == 0) {
    const int64_t until = seat["awayUntil"].as<int64_t>();
    if (serverNow <= 0 || until <= 0) return;
    status = SeatStatus::Away;
    const int64_t remaining = until - serverNow;
    remainingAtSample = remaining > 0 ? static_cast<uint32_t>(remaining) : 0;
    countdownSample = millis();
  } else if (strcmp(next, "occupied") == 0) {
    status = SeatStatus::Occupied;
  } else if (strcmp(next, "available") == 0) {
    status = SeatStatus::Available;
  } else {
    return;
  }

  showExpired = status == SeatStatus::Available &&
                strcmp(seat["lastEvent"] | "", "timeout") == 0;
  seatReady = true;
  lastReply = millis();
}

void handleMessage(const uint8_t* payload, size_t length) {
  JsonDocument message;
  if (deserializeJson(message, payload, length)) return;
  const char* type = message["type"] | "";
  const int64_t serverNow = message["serverNow"].as<int64_t>();

  if (strcmp(type, "serial.reconnect") == 0) {
    seatReady = false;
    sendHello();
    return;
  }
  if (strcmp(type, "snapshot") == 0) {
    for (JsonObjectConst seat : message["seats"].as<JsonArrayConst>()) {
      applySeat(seat, serverNow);
    }
  } else if (strcmp(type, "seat.update") == 0) {
    applySeat(message["seat"].as<JsonObjectConst>(), serverNow);
  } else if (seatReady && strcmp(type, "pong") == 0) {
    lastReply = millis();
  }
}

void handlePress(bool longPress) {
  if (!seatReady) return;

  if (status == SeatStatus::Available && !longPress) {
    sendFrame("{\"type\":\"sensor\",\"seatId\":\"A01\",\"occupied\":true}");
  } else if (status == SeatStatus::Occupied && longPress) {
    sendFrame("{\"type\":\"button\",\"seatId\":\"A01\","
              "\"action\":\"away_start\",\"value\":10}");
  } else if (status == SeatStatus::Occupied) {
    sendFrame("{\"type\":\"button\",\"seatId\":\"A01\",\"action\":\"release\"}");
  } else if (status == SeatStatus::Away) {
    sendFrame("{\"type\":\"button\",\"seatId\":\"A01\",\"action\":\"away_cancel\"}");
  }
}

void readButton(uint32_t now) {
  const bool pressed = digitalRead(BUTTON_PIN) != idleLevel;
  if (pressed != rawPressed) {
    rawPressed = pressed;
    lastRawChange = now;
  }

  if (now - lastRawChange >= 35 && rawPressed != stablePressed) {
    stablePressed = rawPressed;
    if (stablePressed) {
      pressBegan = now;
      longHandled = false;
    } else if (!longHandled) {
      handlePress(false);
    }
  }

  if (stablePressed && rawPressed && !longHandled &&
      now - pressBegan >= LONG_PRESS_MS) {
    longHandled = true;
    handlePress(true);
  }
}

void drawDisplay(uint32_t now) {
  if (now - lastDraw < 200) return;
  lastDraw = now;
  if (status != SeatStatus::Away && !showExpired) {
    display.clear();
    return;
  }

  uint32_t seconds = 0;
  if (status == SeatStatus::Away) {
    const uint32_t elapsed = now - countdownSample;
    if (elapsed < remainingAtSample) {
      seconds = (remainingAtSample - elapsed + 999) / 1000;
    }
  }
  display.showNumberDecEx((seconds / 60) * 100 + seconds % 60,
                          0x40, true, 4, 0);
}

void readSerial() {
  static uint8_t line[4096];
  static size_t length = 0;
  static bool overflow = false;

  while (Serial.available() > 0) {
    int byte = Serial.read();
    if (byte < 0 || byte == '\r') continue;
    if (byte == '\n') {
      if (!overflow && length > 0) handleMessage(line, length);
      length = 0;
      overflow = false;
    } else if (length < sizeof(line) - 1) {
      line[length++] = static_cast<uint8_t>(byte);
    } else {
      overflow = true;
    }
  }
}

void setup() {
  Serial.setRxBufferSize(4096);
  Serial.begin(115200);
  pinMode(BUTTON_PIN, INPUT);
  display.setBrightness(3);
  display.clear();

  // 開機頭 1.5 秒請保持按鈕放開，以讀取閒置電平。
  delay(1500);
  idleLevel = digitalRead(BUTTON_PIN);

  sendHello();
}

void loop() {
  readSerial();
  const uint32_t now = millis();

  if (seatReady && now - lastReply >= 15000) seatReady = false;

  if (!seatReady && now - lastHello >= 2000) {
    sendHello();
  } else if (seatReady && now - lastPing >= 5000) {
    lastPing = now;
    sendFrame("{\"type\":\"ping\"}");
  }
  readButton(now);
  drawDisplay(now);
}
