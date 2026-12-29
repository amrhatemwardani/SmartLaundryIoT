// =====================================================
// Smart Laundry Node - firmware v0.3.0
// Board: ESP32 DevKit V1 (30-pin) | Arduino IDE: "ESP32 Dev Module"
// Included: door switch (debounced), MPU6050 vibration RMS,
//           Wi-Fi with auto-reconnect, 3 status LEDs, offline event queue,
//           HTTPS with TLS verification to Firebase Cloud Functions (me-central1).
// =====================================================
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <Wire.h>
#include <math.h>
#include "secrets.h"
#include "root_ca.h"

#define FW_VERSION "0.3.0"

// ---------- Firebase Cloud Functions endpoints (me-central1) ----------
#ifndef FIREBASE_FUNCTIONS_BASE
  #define FIREBASE_FUNCTIONS_BASE "https://me-central1-iot-smart-laundry.cloudfunctions.net"
#endif

#define EP_HB    FIREBASE_FUNCTIONS_BASE "/deviceHeartbeat"
#define EP_STATE FIREBASE_FUNCTIONS_BASE "/machineState"
#define EP_EVENT FIREBASE_FUNCTIONS_BASE "/deviceEvent"

// ---------- pins (preserved hardware wiring) ----------
const int PIN_SWITCH    = 27;   // magnetic switch -> GND (internal pull-up)
const int PIN_LED_GREEN = 32;   // Wi-Fi status
const int PIN_LED_RED1  = 33;   // door open
const int PIN_LED_RED2  = 25;   // MPU6050 fault
const int PIN_SDA       = 21;
const int PIN_SCL       = 22;

// ---------- timing ----------
const uint8_t       MPU_ADDR           = 0x68;
const unsigned long DEBOUNCE_MS        = 50;
const unsigned long SAMPLE_INTERVAL_MS = 10;    // 100 Hz
const int           WINDOW_SIZE        = 100;   // 1-second window
const float         RUN_THRESHOLD_G    = 0.0;   // 0 = uncalibrated (reports "unknown")
const unsigned long WIFI_RETRY_MS      = 5000;
const unsigned long MPU_RETRY_MS       = 2000;
const unsigned long HEARTBEAT_MS       = 30000; // heartbeat every 30 s
const unsigned long STATE_MS           = 10000; // machine state every 10 s
const unsigned long HTTP_TIMEOUT_MS    = 8000;  // TLS + Cloud Function cold-start margin

// ---------- offline event queue (FIFO, max 5) ----------
#define QUEUE_MAX 5
struct QueuedEvent {
  char event_type[24];
  unsigned long age_ms;
  unsigned long queued_at;
  float vib_rms_g;
  bool  door_open;
};
QueuedEvent eventQueue[QUEUE_MAX];
int queueHead = 0, queueTail = 0, queueCount = 0;

void queueEvent(const char* type, float rms, bool door) {
  if (queueCount >= QUEUE_MAX) {
    queueHead = (queueHead + 1) % QUEUE_MAX;
    queueCount--;
    Serial.println("[QUEUE] full — oldest event dropped");
  }
  QueuedEvent& e = eventQueue[queueTail];
  strncpy(e.event_type, type, sizeof(e.event_type) - 1);
  e.event_type[sizeof(e.event_type) - 1] = '\0';
  e.age_ms    = 0;
  e.queued_at = millis();
  e.vib_rms_g = rms;
  e.door_open = door;
  queueTail   = (queueTail + 1) % QUEUE_MAX;
  queueCount++;
  Serial.printf("[QUEUE] event '%s' queued (%d in queue)\n", type, queueCount);
}

// ---------- sequence counter ----------
char bootId[16];
uint32_t seq = 0;

uint32_t nextSeq() { return ++seq; }

// ---------- door state ----------
int lastReading, stableState;
unsigned long lastChangeTime = 0;
bool doorOpen    = false;
bool doorChanged = false;

// ---------- Wi-Fi state ----------
bool wifiOk = false;
bool wifiWasLost = false;
unsigned long lastWifiAttempt = 0;

// ---------- MPU state ----------
bool mpuOk = false;
int failCount = 0;
unsigned long lastSample = 0, lastInitTry = 0;
float window_buf[WINDOW_SIZE];
int winIdx = 0;
float lastRms = 0.0;
bool  newRms  = false;
bool  mpuFaulted   = false;
bool  mpuRecovered = false;

// ---------- send timers ----------
unsigned long lastHeartbeat = 0;
unsigned long lastState     = 0;
bool          inFlight      = false;

// ---------- MPU helpers ----------
bool writeReg(uint8_t reg, uint8_t val) {
  Wire.beginTransmission(MPU_ADDR);
  Wire.write(reg);
  Wire.write(val);
  return Wire.endTransmission() == 0;
}

bool readRegs(uint8_t reg, uint8_t* buf, size_t len) {
  Wire.beginTransmission(MPU_ADDR);
  Wire.write(reg);
  if (Wire.endTransmission(false) != 0) return false;
  if (Wire.requestFrom((int)MPU_ADDR, (int)len, (int)true) != (int)len) return false;
  for (size_t i = 0; i < len; i++) buf[i] = Wire.read();
  return true;
}

bool initMpu() { return writeReg(0x6B, 0x00); }

bool readAccelMag(float &mag) {
  uint8_t raw[6];
  if (!readRegs(0x3B, raw, 6)) return false;
  int16_t ax = (raw[0] << 8) | raw[1];
  int16_t ay = (raw[2] << 8) | raw[3];
  int16_t az = (raw[4] << 8) | raw[5];
  float x = ax / 16384.0, y = ay / 16384.0, z = az / 16384.0;
  mag = sqrt(x * x + y * y + z * z);
  return true;
}

// ---------- door ----------
void updateDoor() {
  int reading = digitalRead(PIN_SWITCH);
  if (reading != lastReading) {
    lastChangeTime = millis();
    lastReading    = reading;
  }
  if ((millis() - lastChangeTime) > DEBOUNCE_MS && reading != stableState) {
    stableState  = reading;
    bool wasOpen = doorOpen;
    doorOpen     = (stableState == HIGH);
    if (doorOpen != wasOpen) {
      doorChanged = true;
      Serial.printf("[%lu ms] EVENT: door %s\n", millis(), doorOpen ? "OPENED" : "CLOSED");
    }
  }
}

// ---------- Wi-Fi ----------
void updateWifi() {
  bool connected = (WiFi.status() == WL_CONNECTED);
  if (connected && !wifiOk) {
    Serial.printf("[%lu ms] Wi-Fi CONNECTED IP=%s RSSI=%d dBm\n",
                  millis(), WiFi.localIP().toString().c_str(), WiFi.RSSI());
    if (wifiWasLost) {
      wifiWasLost = false;
      queueEvent("wifi_reconnected", lastRms, doorOpen);
    }
  }
  if (!connected && wifiOk) {
    Serial.printf("[%lu ms] Wi-Fi LOST\n", millis());
    wifiWasLost = true;
    lastWifiAttempt = millis();
  }
  wifiOk = connected;
  if (!connected && millis() - lastWifiAttempt > WIFI_RETRY_MS) {
    lastWifiAttempt = millis();
    Serial.println("Trying to (re)connect Wi-Fi...");
    WiFi.disconnect();
    WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  }
}

// ---------- vibration ----------
void computeWindow() {
  float mean = 0;
  for (int i = 0; i < WINDOW_SIZE; i++) mean += window_buf[i];
  mean /= WINDOW_SIZE;
  float sumsq = 0;
  for (int i = 0; i < WINDOW_SIZE; i++) {
    float d = window_buf[i] - mean;
    sumsq += d * d;
  }
  lastRms = sqrt(sumsq / WINDOW_SIZE);
  newRms  = true;

  const char* machine = "unknown";
  if (RUN_THRESHOLD_G > 0) machine = (lastRms > RUN_THRESHOLD_G) ? "running" : "idle";
  Serial.printf("[%lu ms] door=%s vib_rms=%.4f g machine=%s wifi=%s mpu=%s\n",
                millis(), doorOpen ? "OPEN" : "CLOSED", lastRms, machine,
                wifiOk ? "ok" : "down", mpuOk ? "ok" : "fault");
}

void updateMpu() {
  if (!mpuOk) {
    if (millis() - lastInitTry > MPU_RETRY_MS) {
      lastInitTry = millis();
      mpuOk = initMpu();
      if (mpuOk) {
        failCount = 0; winIdx = 0;
        Serial.println("MPU6050 reconnected");
        if (mpuFaulted) { mpuRecovered = true; mpuFaulted = false; }
      }
    }
    return;
  }
  if (millis() - lastSample < SAMPLE_INTERVAL_MS) return;
  lastSample = millis();

  float mag;
  if (!readAccelMag(mag)) {
    if (++failCount >= 5) {
      mpuOk      = false;
      mpuFaulted = true;
      Serial.println("ERROR: MPU6050 not responding (check wires)");
    }
    return;
  }
  failCount = 0;
  window_buf[winIdx++] = mag;
  if (winIdx >= WINDOW_SIZE) { winIdx = 0; computeWindow(); }
}

// ---------- LEDs ----------
void updateLeds() {
  if (wifiOk) digitalWrite(PIN_LED_GREEN, HIGH);
  else        digitalWrite(PIN_LED_GREEN, (millis() / 700) % 2);
  digitalWrite(PIN_LED_RED1, doorOpen ? HIGH : LOW);
  if (!mpuOk) digitalWrite(PIN_LED_RED2, (millis() / 150) % 2);
  else        digitalWrite(PIN_LED_RED2, LOW);
}

// =====================================================
//  HTTPS helper — fresh WiFiClientSecure per request + TLS CA verification
// =====================================================
int httpPost(const char* url, const String& body) {
  if (!wifiOk) return -1;

  WiFiClientSecure client;
  client.setCACert(ROOT_CA_GTS_R4);
  client.setTimeout(HTTP_TIMEOUT_MS / 1000);

  HTTPClient http;
  http.setTimeout(HTTP_TIMEOUT_MS);
  if (!http.begin(client, url)) {
    Serial.printf("[HTTP] begin() failed for %s\n", url);
    return -1;
  }
  http.addHeader("x-device-key",    DEVICE_KEY);
  http.addHeader("x-device-secret", DEVICE_SECRET);
  http.addHeader("Content-Type",    "application/json");

  int code = http.POST(body);
  if (code > 0) {
    String resp = http.getString();
    Serial.printf("[HTTP] POST %s -> %d  %s\n", url, code, resp.c_str());
    if (code == 409) {
      int idx = resp.indexOf("\"last_seq\":");
      if (idx >= 0) {
        uint32_t server_seq = (uint32_t)atol(resp.c_str() + idx + 11);
        seq = server_seq;
        Serial.printf("[HTTP] stale seq — reset local seq to %u\n", seq);
      }
    }
  } else {
    Serial.printf("[HTTP] POST %s failed: %s\n", url, http.errorToString(code).c_str());
  }
  http.end();
  client.stop();
  return code;
}

// =====================================================
//  API call wrappers
// =====================================================
void sendHeartbeat() {
  if (inFlight) return;
  inFlight = true;
  uint32_t s = nextSeq();
  char body[256];
  snprintf(body, sizeof(body),
    "{\"boot_id\":\"%s\",\"seq\":%u,\"fw_version\":\"%s\","
    "\"uptime_ms\":%lu,\"wifi_rssi\":%d,"
    "\"door\":\"%s\",\"mpu_ok\":%s}",
    bootId, s, FW_VERSION,
    millis(), WiFi.RSSI(),
    doorOpen ? "open" : "closed",
    mpuOk    ? "true" : "false"
  );
  httpPost(EP_HB, String(body));
  lastHeartbeat = millis();
  inFlight = false;
}

void sendMachineState() {
  if (inFlight) return;
  inFlight = true;
  uint32_t s = nextSeq();
  const char* stateStr = "unknown";
  if (RUN_THRESHOLD_G > 0 && mpuOk) {
    stateStr = (lastRms > RUN_THRESHOLD_G) ? "running" : "idle";
  }
  char body[320];
  snprintf(body, sizeof(body),
    "{\"boot_id\":\"%s\",\"seq\":%u,"
    "\"vib_rms_g\":%.5f,\"machine_state\":\"%s\","
    "\"source\":\"esp32\",\"door\":\"%s\","
    "\"uptime_ms\":%lu,\"wifi_rssi\":%d,\"mpu_ok\":%s}",
    bootId, s,
    lastRms, stateStr,
    doorOpen ? "open" : "closed",
    millis(), WiFi.RSSI(),
    mpuOk ? "true" : "false"
  );
  httpPost(EP_STATE, String(body));
  lastState = millis();
  inFlight  = false;
}

void sendEvent(const char* eventType, unsigned long ageMs, float rms, bool door) {
  if (inFlight) return;
  inFlight = true;
  uint32_t s = nextSeq();
  char body[320];
  snprintf(body, sizeof(body),
    "{\"boot_id\":\"%s\",\"seq\":%u,"
    "\"event_type\":\"%s\",\"age_ms\":%lu,"
    "\"details\":{"
      "\"door\":\"%s\","
      "\"vib_rms_g\":%.5f,"
      "\"uptime_ms\":%lu"
    "}}",
    bootId, s,
    eventType, ageMs,
    door ? "open" : "closed",
    rms,
    millis()
  );
  int code = httpPost(EP_EVENT, String(body));
  if (code != 200 && code != 409) {
    Serial.printf("[EVENT] send failed (code %d) — event '%s' dropped\n", code, eventType);
  }
  inFlight = false;
}

void drainQueue() {
  while (queueCount > 0 && wifiOk && !inFlight) {
    QueuedEvent& e = eventQueue[queueHead];
    unsigned long totalAge = e.age_ms + (millis() - e.queued_at);
    sendEvent(e.event_type, totalAge, e.vib_rms_g, e.door_open);
    queueHead = (queueHead + 1) % QUEUE_MAX;
    queueCount--;
  }
}

// =====================================================
//  setup / loop
// =====================================================
void setup() {
  Serial.begin(115200);
  delay(500);
  Serial.printf("=== Smart Laundry Node v%s ===\n", FW_VERSION);

  uint32_t rnd = esp_random();
  snprintf(bootId, sizeof(bootId), "%08x", rnd);
  Serial.printf("boot_id = %s\n", bootId);

  pinMode(PIN_SWITCH, INPUT_PULLUP);
  pinMode(PIN_LED_GREEN, OUTPUT);
  pinMode(PIN_LED_RED1,  OUTPUT);
  pinMode(PIN_LED_RED2,  OUTPUT);

  Wire.begin(PIN_SDA, PIN_SCL);
  Wire.setClock(400000);
  mpuOk = initMpu();

  lastReading = digitalRead(PIN_SWITCH);
  stableState = lastReading;
  doorOpen    = (stableState == HIGH);

  WiFi.persistent(false);
  WiFi.mode(WIFI_STA);
  WiFi.begin(WIFI_SSID, WIFI_PASSWORD);
  lastWifiAttempt = millis();

  Serial.printf("Door is %s, MPU6050 %s\n",
                doorOpen ? "OPEN" : "CLOSED",
                mpuOk    ? "OK"   : "NOT FOUND");
}

void loop() {
  updateDoor();
  updateWifi();
  updateMpu();
  updateLeds();

  static bool bootEventSent = false;
  if (wifiOk && !bootEventSent && !inFlight) {
    bootEventSent = true;
    sendEvent("node_boot", 0, lastRms, doorOpen);
  }

  if (wifiOk && queueCount > 0) drainQueue();

  if (doorChanged && !inFlight) {
    doorChanged = false;
    const char* evType = doorOpen ? "door_opened" : "door_closed";
    if (wifiOk) sendEvent(evType, 0, lastRms, doorOpen);
    else        queueEvent(evType, lastRms, doorOpen);
  }

  if (mpuFaulted && !inFlight) {
    mpuFaulted = false;
    if (wifiOk) sendEvent("mpu_fault", 0, 0.0, doorOpen);
    else        queueEvent("mpu_fault", 0.0, doorOpen);
  }
  if (mpuRecovered && !inFlight) {
    mpuRecovered = false;
    if (wifiOk) sendEvent("mpu_recovered", 0, 0.0, doorOpen);
    else        queueEvent("mpu_recovered", 0.0, doorOpen);
  }

  if (wifiOk && newRms && !inFlight && millis() - lastState > STATE_MS) {
    sendMachineState();
  }

  if (wifiOk && !inFlight && millis() - lastHeartbeat > HEARTBEAT_MS) {
    sendHeartbeat();
  }
}
