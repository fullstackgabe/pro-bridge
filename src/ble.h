// Switch 2 Pro Controller over Bluetooth LE (CoreBluetooth). The controller does not speak HID over GATT,
// so SDL can't see it: this connects to it, enables its reports and hands them to the main loop, which
// feeds them to an SDL virtual gamepad (main.c) so they take the same path as a wired controller.
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint32_t buttons;           // report bitfield (bluetooth_interface.md / hid_reports.md, input report 0x05)
    uint16_t stick[4];          // raw 12-bit: left x, left y, right x, right y
    uint32_t imuTimestamp;      // microseconds, controller clock (0 = no motion in this report)
    int16_t accel[3];           // raw, ±8 g
    int16_t gyro[3];            // raw, ±2000 deg/s
} BleReport;

typedef struct {
    uint16_t neutral, max, min;  // same as SDL's Switch2_AxisCalibration
} BleAxisCalibration;

typedef struct {
    BleAxisCalibration axis[4];  // left x, left y, right x, right y
    float gyroBias[3];           // rad/s, as SDL's driver subtracts it (x, y, z of the controller)
    bool valid;
} BleCalibration;

// Starts scanning; a Switch 2 Pro Controller put in pairing mode (SYNC held) is connected. A button press wakes it
// toward the console it is paired with, with an advertisement addressed to that console the Mac never sees.
void bleStart(bool log);
// Connection state as of the last call; reports since the last call are copied to out (up to max).
// Returns the number of reports copied. *connected tells whether a controller is ready.
int bleTakeReports(BleReport *out, int max, bool *connected, BleCalibration *calibration);
