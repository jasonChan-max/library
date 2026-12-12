// Smart Seat Timer: Phase 1 hardware-only test.
// Hardware: ESP32-C3 SuperMini, 3-pin Button Sensor, TM1637 display.
// Button OUT -> GPIO3, VCC -> 3V3, GND -> GND.
// Display CLK -> GPIO4, DIO -> GPIO5, VCC -> 3V3*, GND -> GND.
// * Only connect VCC to 3V3 if the exact TM1637 module supports 3.3V.
// Required Arduino library: TM1637Display by Avishay Orpaz.
#include <TM1637Display.h>

const int BTN_PIN = 3;
const int CLK_PIN = 4;
const int DIO_PIN = 5;
const unsigned long LONG_PRESS_MS = 2000;
const unsigned long DURATION_MS = 10UL * 60UL * 1000UL;
TM1637Display display(CLK_PIN, DIO_PIN);

bool idleLevel = HIGH;
bool lastRawPressed = false;
bool stablePressed = false;
bool handled = false;
bool running = false;
bool expired = false;
unsigned long lastRawChange = 0;
unsigned long pressBegan = 0;
unsigned long startedAt = 0;
unsigned long lastDraw = 0;

void drawSeconds(unsigned int seconds) {
  int minutes = seconds / 60;
  int remSeconds = seconds % 60;
  display.showNumberDecEx(minutes * 100 + remSeconds, 0x40, true, 4, 0);
}

void setup() {
  Serial.begin(115200);
  pinMode(BTN_PIN, INPUT);
  display.setBrightness(3);
  display.clear();
  Serial.println("Do NOT press button during first 1.5 sec; calibrating idle level...");
  delay(1500);
  idleLevel = digitalRead(BTN_PIN);
  Serial.print("Button idle level = ");
  Serial.println(idleLevel);
  Serial.println("Long-press for 2 seconds to START or RESET timer.");
}

void loop() {
  unsigned long now = millis();
  bool rawPressed = digitalRead(BTN_PIN) != idleLevel;
  if (rawPressed != lastRawPressed) {
    lastRawPressed = rawPressed;
    lastRawChange = now;
  }
  if (now - lastRawChange >= 35 && rawPressed != stablePressed) {
    stablePressed = rawPressed;
    if (stablePressed) {
      pressBegan = now;
      handled = false;
    } else {
      handled = false;
    }
  }
  if (stablePressed && !handled && now - pressBegan >= LONG_PRESS_MS) {
    handled = true;
    running = !running;
    expired = false;
    if (running) {
      startedAt = millis();
      Serial.println("START: 10-minute countdown");
    } else {
      Serial.println("RESET: display cleared");
    }
  }

  if (now - lastDraw >= 200) {
    lastDraw = now;
    unsigned int remaining = 600;
    if (expired) {
      remaining = 0;
    } else if (running) {
      unsigned long elapsed = millis() - startedAt;
      remaining = elapsed >= DURATION_MS ? 0 : (DURATION_MS - elapsed + 999) / 1000;
      if (remaining == 0) {
        running = false;
        expired = true;
        Serial.println("TIMEOUT");
      }
    }
    if (running || expired) {
      drawSeconds(remaining);
    } else {
      display.clear();
    }
  }
}
