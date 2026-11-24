#import <AppKit/AppKit.h>
#import <IOSurface/IOSurfaceObjC.h>

NS_ASSUME_NONNULL_BEGIN

/// A finger on the simulator's screen.
typedef NS_ENUM(NSInteger, NemsSimulatorTouch) {
    NemsSimulatorTouchDown,
    NemsSimulatorTouchMove,
    NemsSimulatorTouchUp,
};

/// The simulator's hardware buttons.
typedef NS_ENUM(NSInteger, NemsSimulatorButton) {
    NemsSimulatorButtonHome,
    NemsSimulatorButtonLock,
};

/// One simulator's screen and input, through the private CoreSimulator and SimulatorKit
/// frameworks that Simulator.app and idb use. Every private call in Nems is in this
/// file: a new Xcode that changes them breaks only this, and the pane says so.
///
/// Nothing is linked: `+loadFrameworksFromDeveloperDirectory:` opens them from the
/// Xcode in use, so Nems runs without Xcode.
@interface NemsSimulatorBridge : NSObject

/// Loads CoreSimulator and Xcode's SimulatorKit; nil when they're there, else why not.
+ (nullable NSString *)loadFrameworksFromDeveloperDirectory:(NSString *)developerDirectory;

/// The simulator with this UDID; nil (with `error`) when it isn't found.
- (nullable instancetype)initWithUDID:(NSString *)udid developerDirectory:(NSString *)developerDirectory error:(NSError **)error;
- (instancetype)init NS_UNAVAILABLE;

@property (readonly, copy) NSString *udid;
@property (readonly, copy) NSString *name;
/// Booted and ready for the screen and input.
@property (readonly) BOOL isBooted;
/// The screen in points, and its scale (3 on most iPhones).
@property (readonly) CGSize screenSize;
@property (readonly) CGFloat screenScale;
/// How the device is held, as UIDeviceOrientation (1 portrait, 2 upside down, 3 landscape
/// left, 4 landscape right, 5 face up, 6 face down); 0 when unknown. The screen's surface
/// stays portrait: iOS draws turned inside it.
@property (readonly) NSInteger deviceOrientation;

/// Calls `onSurface` on the main queue with the screen's surface now and whenever it's
/// replaced (a rotation, a reboot). Its pixels change in place: draw it every frame.
/// NO (with `error`) when the device isn't booted or shows no screen.
- (BOOL)startScreen:(void (^)(IOSurface *surface))onSurface error:(NSError **)error;
- (void)stopScreen;

/// A touch at a point of the screen given as fractions of its width and height (0…1).
- (BOOL)touch:(NemsSimulatorTouch)phase at:(CGPoint)ratio error:(NSError **)error;
- (BOOL)pressButton:(NemsSimulatorButton)button down:(BOOL)down error:(NSError **)error;
/// A key down or up from the Mac's keyboard.
- (BOOL)sendKeyEvent:(NSEvent *)event error:(NSError **)error;
/// A key by its USB HID usage (0xE1 is left shift), down or up.
- (BOOL)sendKeyUsage:(uint32_t)usage down:(BOOL)down error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
