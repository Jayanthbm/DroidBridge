#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Publishes a Bluetooth Classic HID SDP record and owns the L2CAP control
/// (0x0011) and interrupt (0x0013) channels used by Android's HID host.
@interface DBBluetoothHIDService : NSObject

@property (nonatomic, copy, nullable) void (^availabilityHandler)(BOOL available, NSString * _Nullable message);
@property (nonatomic, copy, nullable) void (^connectionHandler)(BOOL connected, NSString *address);
@property (nonatomic, copy, nullable) void (^selectedDeviceHandler)(NSString *address);
@property (nonatomic, copy, nullable) void (^readyToSendHandler)(NSString *address);

@property (nonatomic, readonly) NSString *localDeviceName;
@property (nonatomic, readonly) NSArray<NSString *> *connectedAddresses;

- (BOOL)startWithPairingMode:(BOOL)pairingMode
             allowedAddresses:(NSArray<NSString *> *)allowedAddresses
                        error:(NSError **)error;
- (void)setPairingMode:(BOOL)pairingMode;
- (void)stop;
- (void)shutdown;

/// Sends a HID input report. Payload excludes the 0xA1/report-ID prefix.
- (BOOL)sendReportID:(uint8_t)reportID payload:(NSData *)payload toAddress:(NSString *)address;

/// YES when macOS still holds a Classic ACL link to the address, even if this
/// process has no HID channels for it (a session left over from an old launch).
- (BOOL)isHostConnectedToAddress:(NSString *)address;

/// Best-effort drop of a stale HID ACL so the phone stops showing this Mac as
/// connected and can open a fresh pair of channels.
- (void)closeHostConnectionToAddress:(NSString *)address;

@end

NS_ASSUME_NONNULL_END