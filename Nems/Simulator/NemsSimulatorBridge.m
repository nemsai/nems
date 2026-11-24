#import "NemsSimulatorBridge.h"
#import <dlfcn.h>
#import <objc/runtime.h>

// The private API used here, as CoreSimulator and SimulatorKit (Xcode 27) declare it.
// Classes are looked up by name at run time; none is linked.

@protocol NemsSimServiceContext <NSObject>
+ (nullable id)sharedServiceContextForDeveloperDir:(NSString *)developerDir error:(NSError **)error;
- (nullable id)defaultDeviceSetWithError:(NSError **)error;
@end

@protocol NemsSimDeviceSet <NSObject>
- (NSArray *)devices;
@end

@protocol NemsSimDevice <NSObject>
- (NSUUID *)UDID;
- (NSString *)name;
- (unsigned long long)state;
- (nullable id)io;
- (nullable id)deviceType;
@optional
- (BOOL)darwinNotificationGetState:(uint64_t *)state name:(NSString *)name error:(NSError **)error;
@end

@protocol NemsSimDeviceType <NSObject>
- (CGSize)mainScreenSize;
- (float)mainScreenScale;
@end

@protocol NemsSimDeviceIO <NSObject>
- (NSArray *)ioPorts;
@end

@protocol NemsSimDeviceIOPort <NSObject>
- (nullable id)descriptor;
@end

@protocol NemsSimDisplayState <NSObject>
- (unsigned short)displayClass;
@end

@protocol NemsSimDisplayRenderable <NSObject>
- (nullable id)framebufferSurface;
- (nullable id)state;
- (void)registerCallbackWithUUID:(NSUUID *)uuid ioSurfacesChangeCallback:(void (^)(id _Nullable surface, id _Nullable maskedSurface))callback;
- (void)registerCallbackWithUUID:(NSUUID *)uuid ioSurfaceChangeCallback:(void (^)(id _Nullable surface))callback;
- (void)unregisterIOSurfacesChangeCallbackWithUUID:(NSUUID *)uuid;
- (void)unregisterIOSurfaceChangeCallbackWithUUID:(NSUUID *)uuid;
@end

@protocol NemsSimDeviceLegacyHIDClient <NSObject>
- (nullable instancetype)initWithDevice:(id)device error:(NSError **)error;
- (void)sendWithMessage:(void *)message freeWhenDone:(BOOL)freeWhenDone completionQueue:(dispatch_queue_t)queue completion:(void (^)(NSError * _Nullable error))completion;
@end

// SimulatorKit's message builders. Each returns a message from malloc, which the HID
// client frees after sending it (freeWhenDone).
typedef void *(*NemsIndigoMouse)(CGPoint *point, CGPoint * _Nullable secondPoint, uint32_t target, NSEventType type, NSUInteger edge, CGSize scale);
typedef void *(*NemsIndigoButton)(uint32_t source, uint32_t direction, uint32_t target);
typedef void *(*NemsIndigoKeyboardEvent)(NSEvent *event);
typedef void *(*NemsIndigoKeyboardUsage)(uint32_t usage, uint32_t direction);

static NemsIndigoMouse indigoMouse;
static NemsIndigoButton indigoButton;
static NemsIndigoKeyboardEvent indigoKeyboardEvent;
static NemsIndigoKeyboardUsage indigoKeyboardUsage;

/// Where the messages go: the main display, for touches and its buttons alike (checked
/// on iPhone 18 Pro, iOS 27.0: 0x33 does nothing).
static const uint32_t NemsIndigoTargetMainDisplay = 0x32;
static const uint32_t NemsIndigoDown = 1;
static const uint32_t NemsIndigoUp = 2;
/// `SimDevice.state` once booted.
static const unsigned long long NemsSimDeviceStateBooted = 3;

static NSString *const NemsSimulatorErrorDomain = @"NemsSimulator";

static NSError *NemsSimulatorError(NSString *message) {
    return [NSError errorWithDomain:NemsSimulatorErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

/// Keyboard messages come addressed to target 100, which iOS 27 ignores; Simulator.app
/// types through the display's target. The target is the 32-bit field at 0x38, as in
/// button messages; it's only changed while it still reads 100, so a new layout is
/// sent as built rather than corrupted.
static void *NemsAimedAtMainDisplay(void *message) {
    if (!message) return NULL;
    uint32_t *target = (uint32_t *)((char *)message + 0x38);
    if (*target == 100) *target = NemsIndigoTargetMainDisplay;
    return message;
}

@implementation NemsSimulatorBridge {
    id<NemsSimDevice> _device;
    id<NemsSimDisplayRenderable> _display;
    NSUUID *_callbackID;
    BOOL _usesPluralCallback;
    id<NemsSimDeviceLegacyHIDClient> _hid;
    dispatch_queue_t _hidQueue;
}

+ (nullable NSString *)loadFrameworksFromDeveloperDirectory:(NSString *)developerDirectory {
    static NSString *loaded;
    static NSString *failure;
    @synchronized (self) {
        if ([loaded isEqualToString:developerDirectory]) return nil;
        NSString *coreSimulator = @"/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator";
        if (!dlopen(coreSimulator.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL)) {
            return @"The iOS Simulator isn't installed. Install Xcode, then open it once.";
        }
        // <Xcode.app>/Contents/Developer → <Xcode.app>/Contents/SharedFrameworks
        NSString *shared = [[developerDirectory stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"SharedFrameworks"];
        NSString *simulatorKit = [shared stringByAppendingPathComponent:@"SimulatorKit.framework/SimulatorKit"];
        void *handle = dlopen(simulatorKit.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        if (!handle) {
            failure = [NSString stringWithFormat:@"Xcode's simulator framework isn't at %@. Select Xcode with `xcode-select -s`.", shared];
            return failure;
        }
        indigoMouse = (NemsIndigoMouse)dlsym(handle, "IndigoHIDMessageForMouseNSEvent");
        indigoButton = (NemsIndigoButton)dlsym(handle, "IndigoHIDMessageForButton");
        indigoKeyboardEvent = (NemsIndigoKeyboardEvent)dlsym(handle, "IndigoHIDMessageForKeyboardNSEvent");
        indigoKeyboardUsage = (NemsIndigoKeyboardUsage)dlsym(handle, "IndigoHIDMessageForKeyboardArbitrary");
        if (!indigoMouse || !indigoButton || !indigoKeyboardEvent || !indigoKeyboardUsage
            || !NSClassFromString(@"SimServiceContext") || !NSClassFromString(@"_TtC12SimulatorKit24SimDeviceLegacyHIDClient")) {
            return @"This version of Xcode's simulator isn't one Nems knows. Update Nems.";
        }
        loaded = [developerDirectory copy];
        return nil;
    }
}

- (nullable instancetype)initWithUDID:(NSString *)udid developerDirectory:(NSString *)developerDirectory error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    NSString *problem = [NemsSimulatorBridge loadFrameworksFromDeveloperDirectory:developerDirectory];
    if (problem) {
        if (error) *error = NemsSimulatorError(problem);
        return nil;
    }
    Class contextClass = NSClassFromString(@"SimServiceContext");
    NSError *inner;
    id<NemsSimServiceContext> context = [(Class<NemsSimServiceContext>)contextClass sharedServiceContextForDeveloperDir:developerDirectory error:&inner];
    id<NemsSimDeviceSet> set = [context defaultDeviceSetWithError:&inner];
    if (!set) {
        if (error) *error = NemsSimulatorError([NSString stringWithFormat:@"The simulator service didn't answer: %@", inner.localizedDescription ?: @"no reason given"]);
        return nil;
    }
    for (id<NemsSimDevice> device in set.devices) {
        if ([device.UDID.UUIDString caseInsensitiveCompare:udid] == NSOrderedSame) {
            _device = device;
            break;
        }
    }
    if (!_device) {
        if (error) *error = NemsSimulatorError(@"That simulator isn't installed anymore.");
        return nil;
    }
    _udid = [_device.UDID.UUIDString copy];
    _name = [_device.name copy];
    _hidQueue = dispatch_queue_create("dev.nems.simulator.hid", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)dealloc {
    [self stopScreen];
}

- (BOOL)isBooted {
    return _device.state == NemsSimDeviceStateBooted;
}

- (NSInteger)deviceOrientation {
    // backboardd keeps the device's orientation in this notification's state, as
    // UIDeviceOrientation; CoreSimulator reads it from the host.
    if (!self.isBooted || ![_device respondsToSelector:@selector(darwinNotificationGetState:name:error:)]) return 0;
    uint64_t state = 0;
    if (![_device darwinNotificationGetState:&state name:@"com.apple.backboardd.orientation" error:NULL]) return 0;
    return (NSInteger)state;
}

- (CGFloat)screenScale {
    id<NemsSimDeviceType> type = _device.deviceType;
    float scale = [type respondsToSelector:@selector(mainScreenScale)] ? type.mainScreenScale : 0;
    return scale > 0 ? scale : 1;
}

- (CGSize)screenSize {
    id<NemsSimDeviceType> type = _device.deviceType;
    if (![type respondsToSelector:@selector(mainScreenSize)]) return CGSizeZero;
    CGSize pixels = type.mainScreenSize;
    CGFloat scale = self.screenScale;
    return CGSizeMake(pixels.width / scale, pixels.height / scale);
}

// MARK: - Screen

/// The main display's descriptor: it gives the screen as an IOSurface.
- (nullable id<NemsSimDisplayRenderable>)mainDisplay {
    id<NemsSimDeviceIO> io = _device.io;
    if (![io respondsToSelector:@selector(ioPorts)]) return nil;
    id<NemsSimDisplayRenderable> fallback;
    for (id<NemsSimDeviceIOPort> port in io.ioPorts) {
        if (![port respondsToSelector:@selector(descriptor)]) continue;
        id<NemsSimDisplayRenderable> descriptor = port.descriptor;
        if (![descriptor respondsToSelector:@selector(framebufferSurface)]) continue;
        id<NemsSimDisplayState> state = [descriptor respondsToSelector:@selector(state)] ? descriptor.state : nil;
        // Class 0 is the device's own screen; others are CarPlay and external displays.
        if ([state respondsToSelector:@selector(displayClass)] && state.displayClass == 0) return descriptor;
        if (!fallback) fallback = descriptor;
    }
    return fallback;
}

- (BOOL)startScreen:(void (^)(IOSurface *surface))onSurface error:(NSError **)error {
    [self stopScreen];
    if (!self.isBooted) {
        if (error) *error = NemsSimulatorError(@"The simulator isn't booted.");
        return NO;
    }
    id<NemsSimDisplayRenderable> display = [self mainDisplay];
    if (!display) {
        if (error) *error = NemsSimulatorError(@"The simulator shows no screen yet.");
        return NO;
    }
    NSUUID *callbackID = [NSUUID UUID];
    void (^deliver)(id) = ^(id surface) {
        if (!surface) return;
        IOSurface *object = (__bridge IOSurface *)(__bridge IOSurfaceRef)surface;
        dispatch_async(dispatch_get_main_queue(), ^{ onSurface(object); });
    };
    if ([display respondsToSelector:@selector(registerCallbackWithUUID:ioSurfacesChangeCallback:)]) {
        [display registerCallbackWithUUID:callbackID ioSurfacesChangeCallback:^(id surface, id masked) { deliver(surface); }];
        _usesPluralCallback = YES;
    } else if ([display respondsToSelector:@selector(registerCallbackWithUUID:ioSurfaceChangeCallback:)]) {
        [display registerCallbackWithUUID:callbackID ioSurfaceChangeCallback:^(id surface) { deliver(surface); }];
        _usesPluralCallback = NO;
    } else {
        if (error) *error = NemsSimulatorError(@"This version of Xcode's simulator isn't one Nems knows. Update Nems.");
        return NO;
    }
    _display = display;
    _callbackID = callbackID;
    deliver(display.framebufferSurface);
    return YES;
}

- (void)stopScreen {
    if (!_display || !_callbackID) return;
    if (_usesPluralCallback && [_display respondsToSelector:@selector(unregisterIOSurfacesChangeCallbackWithUUID:)]) {
        [_display unregisterIOSurfacesChangeCallbackWithUUID:_callbackID];
    } else if ([_display respondsToSelector:@selector(unregisterIOSurfaceChangeCallbackWithUUID:)]) {
        [_display unregisterIOSurfaceChangeCallbackWithUUID:_callbackID];
    }
    _display = nil;
    _callbackID = nil;
}

// MARK: - Input

- (nullable id<NemsSimDeviceLegacyHIDClient>)hidClient:(NSError **)error {
    if (_hid) return _hid;
    if (!self.isBooted) {
        if (error) *error = NemsSimulatorError(@"The simulator isn't booted.");
        return nil;
    }
    Class hidClass = NSClassFromString(@"_TtC12SimulatorKit24SimDeviceLegacyHIDClient");
    NSError *inner;
    id<NemsSimDeviceLegacyHIDClient> client = [(id<NemsSimDeviceLegacyHIDClient>)[hidClass alloc] initWithDevice:_device error:&inner];
    if (!client) {
        if (error) *error = NemsSimulatorError([NSString stringWithFormat:@"Can't send touches to the simulator: %@", inner.localizedDescription ?: @"no reason given"]);
        return nil;
    }
    _hid = client;
    return client;
}

- (BOOL)send:(void *)message error:(NSError **)error {
    if (!message) {
        if (error) *error = NemsSimulatorError(@"Couldn't make the input event.");
        return NO;
    }
    id<NemsSimDeviceLegacyHIDClient> client = [self hidClient:error];
    if (!client) {
        free(message);
        return NO;
    }
    [client sendWithMessage:message freeWhenDone:YES completionQueue:_hidQueue completion:^(NSError *sendError) {
        if (sendError) NSLog(@"Nems simulator input: %@", sendError);
    }];
    return YES;
}

- (BOOL)touch:(NemsSimulatorTouch)phase at:(CGPoint)ratio error:(NSError **)error {
    NSEventType type = phase == NemsSimulatorTouchDown ? NSEventTypeLeftMouseDown
        : phase == NemsSimulatorTouchUp ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDragged;
    CGPoint point = CGPointMake(MIN(MAX(ratio.x, 0), 1), MIN(MAX(ratio.y, 0), 1));
    // As Simulator.app sends them: a point as fractions of the screen, scaled by 1.
    return [self send:indigoMouse(&point, NULL, NemsIndigoTargetMainDisplay, type, 0, CGSizeMake(1, 1)) error:error];
}

- (BOOL)pressButton:(NemsSimulatorButton)button down:(BOOL)down error:(NSError **)error {
    // Home is source 0 (on devices without a home button too), the side button 1.
    uint32_t source = button == NemsSimulatorButtonHome ? 0x0 : 0x1;
    return [self send:indigoButton(source, down ? NemsIndigoDown : NemsIndigoUp, NemsIndigoTargetMainDisplay) error:error];
}

- (BOOL)sendKeyEvent:(NSEvent *)event error:(NSError **)error {
    return [self send:NemsAimedAtMainDisplay(indigoKeyboardEvent(event)) error:error];
}

- (BOOL)sendKeyUsage:(uint32_t)usage down:(BOOL)down error:(NSError **)error {
    return [self send:NemsAimedAtMainDisplay(indigoKeyboardUsage(usage, down ? NemsIndigoDown : NemsIndigoUp)) error:error];
}

@end
