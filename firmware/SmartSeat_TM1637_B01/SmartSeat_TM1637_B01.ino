// Smart Seat · ESP32-C3 + TM1637 + 按鈕 + 綠燈（Wi-Fi 可配置座位 ID 主版本）
// ----------------------------------------------------------------------------
// 接線（ESP32-C3 SuperMini）：
//   外接按鈕：OUT -> GPIO3，VCC -> 3V3，GND -> GND
//   TM1637 ：CLK -> GPIO4，DIO -> GPIO5，GND -> GND，VCC -> 3V3（確認模組支援 3.3V）
//   共陰 RGB：G 腳經 330 Ω 電阻 -> GPIO7，共陰腳 -> GND
//
// Arduino IDE 2.3.11 設定：
//   開發板：ESP32C3 Dev Module（esp32 by Espressif Systems 3.3.12）
//   USB CDC On Boot：Enabled
//   Serial Monitor：115200 baud
// 所需程式庫：WebSockets (Markus Sattler)、ArduinoJson 7.x、TM1637 (Avishay Orpaz)
//
// 按鍵操作：
//   可用時短按         -> 使用中（Hub 確認後亮綠燈）
//   使用中短按         -> 釋放（變為可用，綠燈滅）
//   使用中長按（>= 2秒）-> 暫離 10 分鐘（顯示倒數，綠燈滅）
//   暫離時短按或長按   -> 返回使用中（取消暫離，綠燈亮）
//   暫離滿 10 分鐘     -> Hub 自動釋放（顯示 00:00，綠燈滅）
// ----------------------------------------------------------------------------

#include <WiFi.h>
#include <WebSocketsClient.h>
#include <ArduinoJson.h>
#include <TM1637Display.h>
#include <cstring>

// ===== 上傳前請修改這裡的設定 =====
#define SEAT_ID "B01"   // 改成你要燒錄的座位編號，例如 "A01" 或 "B01"
#define CLIENT_ID "TM1637-" SEAT_ID
#define FW_VERSION "tm1637-wifi-led-b01"

const char* WIFI_NAME = "Yanice";
const char* WIFI_PASSWORD = "填入_Yanice_的_Wi-Fi_密碼";
const char* HUB_HOST = "填入_Windows_WLAN_IPv4";  // 例如啟動器顯示的 192.168.x.x 或 172.20.10.x
constexpr uint16_t HUB_PORT = 8080;
// ==================================

WebSocketsClient socket;
bool socketConnected = false;
bool wifiWasConnected = false;

constexpr int BUTTON_PIN = 3;
constexpr int DISPLAY_CLK = 4;
constexpr int DISPLAY_DIO = 5;
constexpr int STATUS_LED_PIN = 7;
constexpr uint32_t LONG_PRESS_MS = 2000;
constexpr uint32_t DEBOUNCE_MS = 35;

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

void sendFrame(const char* frame) {
  socket.sendTXT(frame);
}

void sendHello() {
  lastHello = millis();
  sendFrame(
      "{\"type\":\"hello\",\"role\":\"device\",\"clientId\":\"" CLIENT_ID "\","
      "\"seatId\":\"" SEAT_ID "\",\"fw\":\"" FW_VERSION "\","
      "\"caps\":{\"compactSnapshot\":true}}");
}

void applySeat(JsonObjectConst seat, int64_t serverNow) {
  if (strcmp(seat["seatId"] | "", SEAT_ID) != 0) return;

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
  if (!seatReady) Serial.println(SEAT_ID " ready");
  seatReady = true;
  lastReply = millis();
}

void handleMessage(const uint8_t* payload, size_t length) {
  JsonDocument message;
  if (deserializeJson(message, payload, length)) return;

  const char* type = message["type"] | "";
  const int64_t serverNow = message["serverNow"].as<int64_t>();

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
  if (!socketConnected || !seatReady) {
    Serial.println("Button detected; waiting for Hub");
    return;
  }

  if (status == SeatStatus::Available && !longPress) {
    sendFrame("{\"type\":\"sensor\",\"seatId\":\"" SEAT_ID "\",\"occupied\":true}");
  } else if (status == SeatStatus::Occupied && longPress) {
    sendFrame("{\"type\":\"button\",\"seatId\":\"" SEAT_ID "\","
              "\"action\":\"away_start\",\"value\":10}");
  } else if (status == SeatStatus::Occupied) {
    sendFrame("{\"type\":\"button\",\"seatId\":\"" SEAT_ID "\",\"action\":\"release\"}");
  } else if (status == SeatStatus::Away) {
    // 暫離時，短按和長按都返回使用中
    sendFrame("{\"type\":\"button\",\"seatId\":\"" SEAT_ID "\",\"action\":\"away_cancel\"}");
  }
}

void readButton(uint32_t now) {
  const bool pressed = digitalRead(BUTTON_PIN) != idleLevel;
  if (pressed != rawPressed) {
    rawPressed = pressed;
    lastRawChange = now;
  }

  if (now - lastRawChange >= DEBOUNCE_MS && rawPressed != stablePressed) {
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

void showWaiting() {
  const uint8_t dashes[] = {0x40, 0x40, 0x40, 0x40};
  display.setSegments(dashes);
}

void drawDisplay(uint32_t now) {
  if (now - lastDraw < 200) return;
  lastDraw = now;

  if (!seatReady) {
    showWaiting();
    return;
  }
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

void onSocketEvent(WStype_t event, uint8_t* payload, size_t length) {
  if (event == WStype_CONNECTED) {
    socketConnected = true;
    seatReady = false;
    Serial.println("Hub connected");
    sendHello();
  } else if (event == WStype_DISCONNECTED) {
    socketConnected = false;
    seatReady = false;
  } else if (event == WStype_TEXT) {
    handleMessage(payload, length);
  }
}

void setup() {
  Serial.begin(115200);
  pinMode(BUTTON_PIN, INPUT);
  pinMode(STATUS_LED_PIN, OUTPUT);
  digitalWrite(STATUS_LED_PIN, LOW);
  display.setBrightness(3);
  showWaiting();

  // 開機頭 1.5 秒請保持按鈕放開，以讀取閒置電平。
  delay(1500);
  idleLevel = digitalRead(BUTTON_PIN);

  WiFi.mode(WIFI_STA);
  WiFi.setAutoReconnect(true);
  WiFi.begin(WIFI_NAME, WIFI_PASSWORD);

  Serial.print("Connecting to Wi-Fi: ");
  Serial.println(WIFI_NAME);
  Serial.print("Hub address: ");
  Serial.println(HUB_HOST);

  socket.onEvent(onSocketEvent);
  socket.setReconnectInterval(2000);
  socket.begin(HUB_HOST, HUB_PORT, "/ws?role=device&id=" CLIENT_ID);
}

void loop() {
  if (WiFi.status() == WL_CONNECTED) {
    if (!wifiWasConnected) {
      wifiWasConnected = true;
      Serial.print("Wi-Fi connected, ESP32 IP: ");
      Serial.println(WiFi.localIP());
    }
    socket.loop();
  } else if (wifiWasConnected) {
    wifiWasConnected = false;
    socketConnected = false;
    seatReady = false;
    socket.disconnect();
    Serial.println("Wi-Fi disconnected");
  }

  const uint32_t now = millis();

  if (socketConnected) {
    if (seatReady && now - lastReply >= 15000) seatReady = false;

    if (!seatReady && now - lastHello >= 2000) {
      sendHello();
    } else if (seatReady && now - lastPing >= 5000) {
      lastPing = now;
      sendFrame("{\"type\":\"ping\"}");
    }
  }

  digitalWrite(STATUS_LED_PIN,
               seatReady && status == SeatStatus::Occupied ? HIGH : LOW);
  readButton(now);
  drawDisplay(now);
}
