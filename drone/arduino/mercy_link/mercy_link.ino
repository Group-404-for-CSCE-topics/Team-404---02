// MercyDrones link: the flight-controller end of the companion computer's
// serial line protocol (drone/adapters/serial_line.py has the full spec).
//
//   Companion computer (agent.py --serial)  <── USB / UART, 115200 ──>  this board
//
// This sketch only parses commands, runs a dead-man timer and reports state.
// It does NOT fly anything: fill in the hook functions marked HOOK with your
// own stabilization / motor code. Until you do, every command is accepted and
// printed so the whole chain (app → AWS → agent → here) can be tested on a
// bench with the propellers off.

#include <Arduino.h>

const unsigned long BAUD = 115200;
const unsigned long STATE_EVERY_MS = 250;    // agent wants >= 2 per second
const unsigned long VELOCITY_DEADMAN_MS = 1500;  // no VEL for this long -> hold

// ------------------------------------------------------------ flight state
// HOOK: keep these up to date from your GPS, barometer, IMU and battery sensor.
float lat = 0, lon = 0;        // degrees; 0,0 = no GPS fix yet
float altM = 0;                // metres above takeoff
float headingDeg = 0;          // 0 = north, clockwise
float speedMps = 0;            // ground speed
int batteryPct = -1;           // -1 = unknown
bool armed = false, inAir = false;
float homeLat = 0, homeLon = 0;
bool homeSet = false;

enum Mode { IDLE, TAKING_OFF, HOLDING, VELOCITY, GOING_TO, LANDING, RETURNING };
Mode mode = IDLE;
float cmdForward = 0, cmdRight = 0, cmdUp = 0, cmdYawRate = 0;  // VELOCITY mode setpoint
float targetLat = 0, targetLon = 0, targetAlt = 0;              // GOING_TO / TAKING_OFF
unsigned long lastVelocityMs = 0;

// --------------------------------------------------------------- HOOKS
// Replace the bodies with real flight code. Keep each one quick: no delay().

void hookTakeoff(float alt) { armed = true; inAir = true; altM = alt; }   // HOOK: arm, climb to alt, hold
void hookLand() { inAir = false; armed = false; altM = 0; }               // HOOK: descend and disarm
void hookHold() { speedMps = 0; }                                         // HOOK: zero velocity, hold position
void hookReturnHome() { hookLand(); }                                     // HOOK: fly to home, then land
void hookGoto(float la, float lo, float alt) { lat = la; lon = lo; altM = alt; }  // HOOK: fly to point
void hookVelocity(float fwd, float right, float up, float yawRate) {      // HOOK: body-frame velocity
  speedMps = sqrt(fwd * fwd + right * right);
}
bool hookDropPayload() { return false; }                                  // HOOK: open the release; true if done
void hookReadSensors() {}                                                 // HOOK: refresh lat/lon/alt/etc.

// ------------------------------------------------------------- protocol

void sendState() {
  Serial.print(F("STATE "));
  Serial.print(lat, 7); Serial.print(' ');
  Serial.print(lon, 7); Serial.print(' ');
  Serial.print(altM, 1); Serial.print(' ');
  Serial.print(headingDeg, 0); Serial.print(' ');
  Serial.print(speedMps, 1); Serial.print(' ');
  Serial.print(batteryPct); Serial.print(' ');
  Serial.print(armed ? 1 : 0); Serial.print(' ');
  Serial.println(inAir ? 1 : 0);
}

void refuse(const char *why) {
  Serial.print(F("ERR "));
  Serial.println(why);
}

// Splits `line` in place on spaces; returns the number of fields.
int split(char *line, char *fields[], int maxFields) {
  int n = 0;
  for (char *tok = strtok(line, " "); tok && n < maxFields; tok = strtok(NULL, " ")) fields[n++] = tok;
  return n;
}

void handle(char *line) {
  char *f[6];
  int n = split(line, f, 6);
  if (n == 0) return;
  String cmd = f[0];

  if (cmd == "TAKEOFF" && n == 2) {
    if (inAir) return refuse("already flying");
    if (!homeSet && lat != 0) { homeLat = lat; homeLon = lon; homeSet = true; }
    mode = TAKING_OFF; targetAlt = atof(f[1]); hookTakeoff(targetAlt);
  } else if (cmd == "LAND" && n == 1) {
    mode = LANDING; hookLand();
  } else if (cmd == "HOLD" && n == 1) {
    mode = HOLDING; hookHold();
  } else if (cmd == "HOME" && n == 1) {
    mode = RETURNING; hookReturnHome();
  } else if (cmd == "GOTO" && n == 4) {
    mode = GOING_TO; targetLat = atof(f[1]); targetLon = atof(f[2]); targetAlt = atof(f[3]);
    hookGoto(targetLat, targetLon, targetAlt);
  } else if (cmd == "VEL" && n == 5) {
    if (!inAir) return refuse("on the ground");
    mode = VELOCITY; lastVelocityMs = millis();
    cmdForward = atof(f[1]); cmdRight = atof(f[2]); cmdUp = atof(f[3]); cmdYawRate = atof(f[4]);
    hookVelocity(cmdForward, cmdRight, cmdUp, cmdYawRate);
  } else if (cmd == "DROP" && n == 1) {
    if (!hookDropPayload()) refuse("no payload release");
  } else {
    refuse("unknown command");
  }
}

// ----------------------------------------------------------------- main

char buffer[96];
size_t used = 0;
unsigned long lastStateMs = 0;

void setup() {
  Serial.begin(BAUD);
  Serial.println(F("mercy_link ready"));
}

void loop() {
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\n' || c == '\r') {
      if (used > 0) { buffer[used] = '\0'; handle(buffer); used = 0; }
    } else if (used < sizeof(buffer) - 1) {
      buffer[used++] = c;
    } else {
      used = 0;  // line too long: drop it
      refuse("line too long");
    }
  }

  // Dead-man: the companion computer stopped sending stick input.
  if (mode == VELOCITY && millis() - lastVelocityMs > VELOCITY_DEADMAN_MS) {
    mode = HOLDING;
    hookHold();
  }

  hookReadSensors();
  if (millis() - lastStateMs >= STATE_EVERY_MS) {
    lastStateMs = millis();
    sendState();
    // Repeat the home point now and then, so a restarted agent learns it too.
    static uint8_t sinceHome = 0;
    if (homeSet && ++sinceHome >= 20) {
      sinceHome = 0;
      Serial.print(F("HOMEPOS ")); Serial.print(homeLat, 7); Serial.print(' '); Serial.println(homeLon, 7);
    }
  }
}
