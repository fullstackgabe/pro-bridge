// Switch 2 Pro Controller over Bluetooth LE: see ble.h. Protocol from github.com/ndeadly/switch2_controller_research
// (bluetooth_interface.md, commands.md, hid_reports.md). No pairing: the controller talks to any central that
// connects, and the Mac's Bluetooth stack never starts SMP pairing (which makes the controller hang up) because
// none of the attributes used here asks for encryption.
#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#include <pthread.h>
#include "ble.h"

#define REPORT_QUEUE 256
#define NINTENDO_COMPANY_ID 0x0553
#define PRO_CONTROLLER_2_PID 0x2069

static NSString *const kInitialise = @"00c5af5d-1964-4e30-8f51-1956f96bd282";
static NSString *const kInput = @"ab7de9be-89fe-49ad-828f-118f09df7fd2";      // input report 0x05, common to all
static NSString *const kCommand = @"649d4ac9-8eb7-4e6c-af44-1ea54fe5f005";    // command requests
static NSString *const kResponse = @"c765a961-d9d8-4d36-a20a-5315b111836a";   // command responses
static NSString *const kSetupService = @"00c5af5d-1964-4e30-8f51-1956f96bd280";  // holds kInitialise
static NSString *const kReportService = @"ab7de9be-89fe-49ad-828f-118f09df7fd0"; // holds the other three

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static BleReport queue[REPORT_QUEUE];
static int queueHead, queueCount;
static bool ready;
static BleCalibration calibration;
static bool logging;

#define LOG(...) do { if (logging) NSLog(__VA_ARGS__); } while (0)

static uint16_t u16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }

// SDL's ParseStickCalibration: nine bytes, three pairs of packed 12-bit values (neutral, max, min).
static void parseStick(BleAxisCalibration *x, BleAxisCalibration *y, const uint8_t *d) {
    x->neutral = (uint16_t)(d[0] | (d[1] & 0x0F) << 8);
    y->neutral = (uint16_t)(d[1] >> 4 | d[2] << 4);
    x->max = (uint16_t)(d[3] | (d[4] & 0x0F) << 8);
    y->max = (uint16_t)(d[4] >> 4 | d[5] << 4);
    x->min = (uint16_t)(d[6] | (d[7] & 0x0F) << 8);
    y->min = (uint16_t)(d[7] >> 4 | d[8] << 4);
}

static bool plausible(const BleAxisCalibration *a) {
    return a->neutral > 1000 && a->neutral < 3000 && a->max > 500 && a->max < 2500 && a->min > 500 && a->min < 2500;
}

// The calibration the patched SDL keeps when the controller is read over USB (patches/sdl-switch2-macos-usb.patch):
// used when the flash can't be read over Bluetooth.
static bool loadCachedCalibration(BleCalibration *out) {
    const char *home = getenv("HOME");
    if (!home) return false;
    char path[1024];
    snprintf(path, sizeof(path), "%s/Library/Caches/sdl-switch2-%04x.cal", home, PRO_CONTROLLER_2_PID);
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    struct { uint32_t magic; uint16_t stick[12]; float bias[3]; } cache;
    bool ok = fread(&cache, sizeof(cache), 1, f) == 1 && cache.magic == 0x32435753;
    fclose(f);
    if (!ok) return false;
    for (int i = 0; i < 4; i++) out->axis[i] = (BleAxisCalibration){cache.stick[i * 3], cache.stick[i * 3 + 1], cache.stick[i * 3 + 2]};
    memcpy(out->gyroBias, cache.bias, sizeof(out->gyroBias));
    out->valid = true;
    return true;
}

// The last controller and its calibration, so a reconnection needs no scan and no flash reads.
typedef struct { uint32_t magic; char identifier[40]; BleCalibration calibration; } KnownController;
#define KNOWN_CONTROLLER_MAGIC 0x45424250 /* "PBBE" */

static NSString *knownControllerPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/pro-bridge-bluetooth.dat"];
}

static bool loadKnownController(KnownController *out) {
    NSData *d = [NSData dataWithContentsOfFile:knownControllerPath()];
    if (d.length != sizeof(*out)) return false;
    memcpy(out, d.bytes, sizeof(*out));
    out->identifier[sizeof(out->identifier) - 1] = 0;
    return out->magic == KNOWN_CONTROLLER_MAGIC;
}

static void saveKnownController(NSUUID *identifier, const BleCalibration *cal) {
    KnownController k = {.magic = KNOWN_CONTROLLER_MAGIC, .calibration = *cal};
    strlcpy(k.identifier, identifier.UUIDString.UTF8String, sizeof(k.identifier));
    [[NSData dataWithBytes:&k length:sizeof(k)] writeToFile:knownControllerPath() atomically:YES];
}

typedef struct { uint8_t command, step; uint32_t flashAddress; } Pending;

@interface Bridge : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@end

@implementation Bridge {
    CBCentralManager *_central;
    CBPeripheral *_peripheral;
    CBCharacteristic *_command, *_response, *_input, *_initialise;
    NSMutableArray<NSData *> *_commands;
    Pending _pending;
    unsigned _sequence;
    BleCalibration _calibration;
    bool _calibrationFromCache;
    bool _connected;
    uint64_t _started;
    dispatch_queue_t _queue;
}

static uint64_t milliseconds(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("pro-bridge.ble", DISPATCH_QUEUE_SERIAL);
        _central = [[CBCentralManager alloc] initWithDelegate:self queue:_queue];
    }
    return self;
}

- (void)scan {
    if (_central.state != CBManagerStatePoweredOn || _connected) return;
    [_central scanForPeripheralsWithServices:nil options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
}

- (void)connect:(CBPeripheral *)peripheral {
    _peripheral = peripheral;
    peripheral.delegate = self;
    _started = milliseconds();
    [_central connectPeripheral:peripheral options:nil];
    // CoreBluetooth never gives up on a pending connection: if the controller leaves SYNC mode first,
    // cancel it and scan again, or the bridge would wait forever.
    unsigned sequence = ++_sequence;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), _queue, ^{
        if (sequence != self->_sequence || self->_connected || self->_peripheral != peripheral) return;
        [self forget:@"connection timed out, hold SYNC again"];
        [self->_central cancelPeripheralConnection:peripheral];
    });
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state == CBManagerStateUnauthorized) NSLog(@"Bluetooth: permission denied (System Settings > Privacy > Bluetooth)");
    if (central.state != CBManagerStatePoweredOn) return;
    LOG(@"Bluetooth: waiting for a Switch 2 Pro Controller (hold its SYNC button)");
    [self scan];
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)advertisementData RSSI:(NSNumber *)RSSI {
    NSData *data = advertisementData[CBAdvertisementDataManufacturerDataKey];
    const uint8_t *m = data.bytes;
    if (data.length < 9 || u16(m) != NINTENDO_COMPANY_ID || u16(m + 5) != 0x057E || u16(m + 7) != PRO_CONTROLLER_2_PID) return;
    if (_peripheral) return;   // already connecting or connected
    [central stopScan];
    LOG(@"Bluetooth: found %@, connecting", peripheral.identifier.UUIDString);
    [self connect:peripheral];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    if (peripheral != _peripheral) return;
    _connected = true;
    [central stopScan];
    LOG(@"Bluetooth: connected (%llu ms)", milliseconds() - _started);
    _started = milliseconds();
    [peripheral discoverServices:@[[CBUUID UUIDWithString:kSetupService], [CBUUID UUIDWithString:kReportService]]];
}

- (void)forget:(NSString *)why {
    LOG(@"Bluetooth: %@", why);
    pthread_mutex_lock(&lock);
    ready = false;
    queueCount = 0;
    pthread_mutex_unlock(&lock);
    _connected = false;
    _peripheral = nil;
    _command = _response = _input = _initialise = nil;
    _commands = nil;
    _sequence++;
    [self scan];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    if (peripheral == _peripheral) [self forget:[NSString stringWithFormat:@"could not connect (%@)", error.localizedDescription]];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
    if (peripheral == _peripheral) [self forget:@"controller disconnected"];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    for (CBService *service in peripheral.services) {
        bool setup = [service.UUID.UUIDString.lowercaseString isEqualToString:kSetupService];
        NSArray *uuids = setup ? @[kInitialise] : @[kInput, kCommand, kResponse];
        NSMutableArray *wanted = [NSMutableArray array];
        for (NSString *u in uuids) [wanted addObject:[CBUUID UUIDWithString:u]];
        [peripheral discoverCharacteristics:wanted forService:service];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
    for (CBCharacteristic *c in service.characteristics) {
        NSString *uuid = c.UUID.UUIDString.lowercaseString;
        if ([uuid isEqualToString:kCommand]) _command = c;
        else if ([uuid isEqualToString:kResponse]) _response = c;
        else if ([uuid isEqualToString:kInput]) _input = c;
        else if ([uuid isEqualToString:kInitialise]) _initialise = c;
    }
    if (!_command || !_response || !_input || !_initialise || _commands) return;
    LOG(@"Bluetooth: services found (%llu ms)", milliseconds() - _started);
    [peripheral setNotifyValue:YES forCharacteristic:_response];
    [peripheral setNotifyValue:YES forCharacteristic:_input];
    uint8_t initialise[] = {0x01, 0x00};
    [peripheral writeValue:[NSData dataWithBytes:initialise length:2] forCharacteristic:_initialise type:CBCharacteristicWriteWithResponse];
}

static NSData *command(uint8_t command, uint8_t step, const uint8_t *payload, uint8_t length) {
    NSMutableData *d = [NSMutableData dataWithLength:8 + length];
    uint8_t *p = d.mutableBytes;
    p[0] = command; p[1] = 0x91; p[2] = 0x01; p[3] = step; p[5] = length;
    memcpy(p + 8, payload, length);
    return d;
}

static NSData *flashRead(uint32_t address) {
    uint8_t payload[8] = {0x40, 0x7e, 0, 0, (uint8_t)address, (uint8_t)(address >> 8), (uint8_t)(address >> 16), (uint8_t)(address >> 24)};
    return command(0x02, 0x04, payload, sizeof(payload));
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (characteristic != _initialise || _commands) return;
    // Buttons, sticks and motion (feature bits 0, 1, 2), player light 1, then the stick and gyro calibration.
    const uint8_t features[] = {0x07, 0, 0, 0}, light[] = {0x01, 0, 0, 0, 0, 0, 0, 0};
    _commands = [NSMutableArray arrayWithArray:@[
        command(0x0C, 0x02, features, 4), command(0x0C, 0x04, features, 4), command(0x09, 0x07, light, 8),
    ]];
    memset(&_calibration, 0, sizeof(_calibration));
    KnownController known;
    _calibrationFromCache = loadKnownController(&known) && known.calibration.valid &&
                            [@(known.identifier) isEqualToString:peripheral.identifier.UUIDString];
    if (_calibrationFromCache) _calibration = known.calibration;
    else [_commands addObjectsFromArray:@[flashRead(0x13040), flashRead(0x13080), flashRead(0x130C0), flashRead(0x1FC040), flashRead(0x1FC080)]];
    [self next];
}

- (void)next {
    if (!_peripheral) return;
    if (!_commands.count) {
        bool fromFlash = _calibration.valid && !_calibrationFromCache;
        if (fromFlash) saveKnownController(_peripheral.identifier, &_calibration);
        else if (!_calibration.valid) loadCachedCalibration(&_calibration);
        pthread_mutex_lock(&lock);
        calibration = _calibration;
        queueCount = 0;
        ready = true;
        pthread_mutex_unlock(&lock);
        NSLog(@"Bluetooth: Switch 2 Pro Controller ready in %llu ms (stick calibration %@)", milliseconds() - _started,
              _calibrationFromCache ? @"saved" : fromFlash ? @"from the controller" : _calibration.valid ? @"from the USB cache" : @"missing");
        return;
    }
    NSData *d = _commands.firstObject;
    [_commands removeObjectAtIndex:0];
    const uint8_t *p = d.bytes;
    _pending = (Pending){p[0], p[3], p[0] == 0x02 ? (uint32_t)(p[12] | p[13] << 8 | p[14] << 16 | (uint32_t)p[15] << 24) : 0};
    unsigned sequence = ++_sequence;
    [_peripheral writeValue:d forCharacteristic:_command type:CBCharacteristicWriteWithoutResponse];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), _queue, ^{
        if (sequence != self->_sequence) return;
        LOG(@"Bluetooth: no answer to command %02x/%d", self->_pending.command, self->_pending.step);
        [self next];
    });
}

- (void)handleResponse:(NSData *)data {
    const uint8_t *r = data.bytes;
    if (data.length < 8 || r[0] != _pending.command || r[3] != _pending.step) return;
    _sequence++;  // cancels the timeout
    if (_pending.command == 0x02 && data.length >= 0x10 + 0x40) {
        const uint8_t *block = r + 0x10;  // as over USB (SDL's ReadFlashBlock): 8-byte header, 8-byte echo, data
        BleCalibration *c = &_calibration;
        switch (_pending.flashAddress) {
        case 0x13040:
            memcpy(&c->gyroBias[0], block + 4, 4); memcpy(&c->gyroBias[1], block + 8, 4); memcpy(&c->gyroBias[2], block + 12, 4);
            break;
        case 0x13080: parseStick(&c->axis[0], &c->axis[1], block + 0x28); break;
        case 0x130C0: parseStick(&c->axis[2], &c->axis[3], block + 0x28); break;
        case 0x1FC040: if (block[0] == 0xb2 && block[1] == 0xa1) parseStick(&c->axis[0], &c->axis[1], block + 2); break;
        case 0x1FC080: if (block[0] == 0xb2 && block[1] == 0xa1) parseStick(&c->axis[2], &c->axis[3], block + 2); break;
        }
        c->valid = plausible(&c->axis[0]) && plausible(&c->axis[1]) && plausible(&c->axis[2]) && plausible(&c->axis[3]);
    }
    [self next];
}

- (void)handleInput:(NSData *)data {
    if (data.length < 0x3C) return;
    const uint8_t *d = data.bytes;
    BleReport report = {0};
    report.buttons = (uint32_t)(d[4] | d[5] << 8 | d[6] << 16 | (uint32_t)d[7] << 24);
    uint32_t left = (uint32_t)(d[10] | d[11] << 8 | d[12] << 16), right = (uint32_t)(d[13] | d[14] << 8 | d[15] << 16);
    report.stick[0] = left & 0xFFF; report.stick[1] = (uint16_t)(left >> 12);
    report.stick[2] = right & 0xFFF; report.stick[3] = (uint16_t)(right >> 12);
    const uint8_t *m = d + 0x2A;
    report.imuTimestamp = (uint32_t)(m[0] | m[1] << 8 | m[2] << 16 | (uint32_t)m[3] << 24);
    for (int i = 0; i < 3; i++) {
        report.accel[i] = (int16_t)u16(m + 6 + i * 2);
        report.gyro[i] = (int16_t)u16(m + 12 + i * 2);
    }
    pthread_mutex_lock(&lock);
    if (ready) {
        queue[(queueHead + queueCount) % REPORT_QUEUE] = report;
        if (queueCount < REPORT_QUEUE) queueCount++; else queueHead = (queueHead + 1) % REPORT_QUEUE;
    }
    pthread_mutex_unlock(&lock);
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
    if (error || !characteristic.value) return;
    if (characteristic == _input) [self handleInput:characteristic.value];
    else if (characteristic == _response) [self handleResponse:characteristic.value];
}
@end

static Bridge *bridge;

void bleStart(bool log) {
    logging = log;
    if (!bridge) bridge = [[Bridge alloc] init];
}

int bleTakeReports(BleReport *out, int max, bool *connected, BleCalibration *cal) {
    pthread_mutex_lock(&lock);
    int n = queueCount < max ? queueCount : max;
    for (int i = 0; i < n; i++) out[i] = queue[(queueHead + i) % REPORT_QUEUE];
    queueHead = (queueHead + n) % REPORT_QUEUE;
    queueCount -= n;
    *connected = ready;
    if (cal) *cal = calibration;
    pthread_mutex_unlock(&lock);
    return n;
}
