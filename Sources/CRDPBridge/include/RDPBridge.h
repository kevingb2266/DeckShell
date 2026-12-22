//
//  RDPBridge.h
//  DeckShell
//
//  Objective-C wrapper around FreeRDP 3 (libfreerdp3 / libfreerdp-client3 / libwinpr3).
//
//  One `RDPBridge` is one RDP session. The FreeRDP event loop runs on a private thread;
//  frame updates and state changes are reported to the delegate on the main queue.
//

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, RDPState) {
    RDPStateIdle = 0,
    RDPStateConnecting,
    RDPStateConnected,
    RDPStateDisconnected,
};

/// Where the Command key is sent to on the remote side.
typedef NS_ENUM(NSInteger, RDPCommandKeyMapping) {
    RDPCommandKeyMappingControl = 0,
    RDPCommandKeyMappingWindows = 1,
};

/// Connection parameters, all copied when the session starts.
@interface RDPConfiguration : NSObject
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSUInteger port;
@property (nonatomic, copy, nullable) NSString *username;
@property (nonatomic, copy, nullable) NSString *password;
@property (nonatomic, copy, nullable) NSString *domain;
/// Desktop size in pixels. Width or height of 0 means "follow the window".
@property (nonatomic, assign) NSInteger width;
@property (nonatomic, assign) NSInteger height;
/// 16, 24 or 32 bits per pixel.
@property (nonatomic, assign) NSInteger colorDepth;
/// YES accepts any server certificate without asking.
@property (nonatomic, assign) BOOL skipCertificateVerification;
/// Enables performance options suited to a local area network.
@property (nonatomic, assign) BOOL desktopBackground;
@property (nonatomic, assign) BOOL fontSmoothing;
@property (nonatomic, assign) BOOL desktopComposition;
@end

@class RDPBridge;

@protocol RDPBridgeDelegate <NSObject>
@required
/// State moved on, with a human readable reason when the session ended.
- (void)rdpBridge:(RDPBridge *)bridge didChangeState:(RDPState)state message:(nullable NSString *)message;

@optional
/// The remote desktop size changed (also sent once right after connecting).
- (void)rdpBridge:(RDPBridge *)bridge didResizeToWidth:(NSInteger)width height:(NSInteger)height;

/// A new frame is ready. `image` is a snapshot: keep it with `CGImageRetain` if you store it.
- (void)rdpBridge:(RDPBridge *)bridge didUpdateFrame:(CGImageRef)image dirtyRect:(CGRect)dirtyRect;

/// Asks whether to trust a server certificate. Called on the session thread; must answer
/// synchronously. Return 1 to trust, 2 to trust for this session only, 0 to reject.
- (NSInteger)rdpBridge:(RDPBridge *)bridge acceptCertificateWithHost:(NSString *)host
             commonName:(nullable NSString *)commonName
                 issuer:(nullable NSString *)issuer
            fingerprint:(nullable NSString *)fingerprint;

/// A logon error or disconnect reason from the server.
- (void)rdpBridge:(RDPBridge *)bridge didReceiveLogonInfo:(NSString *)info;
@end

@interface RDPBridge : NSObject

@property (nonatomic, weak, nullable) id<RDPBridgeDelegate> delegate;
@property (nonatomic, readonly) RDPState state;
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;

- (instancetype)initWithDelegate:(nullable id<RDPBridgeDelegate>)delegate;

/// Connects and starts the session thread. Does nothing if a session is already running.
- (void)connectWithConfiguration:(RDPConfiguration *)configuration;

/// Asks the session to end. The delegate's state change follows on the main queue.
- (void)disconnect;

#pragma mark - Input

/// Sends a pointer event. `flags` are FreeRDP `PTR_FLAGS_*`; coordinates are desktop pixels.
- (void)sendMouseEvent:(NSUInteger)flags x:(NSUInteger)x y:(NSUInteger)y;

/// Presses or releases a key by PS/2 scan code. `extended` marks the extended keypad range.
- (void)sendScanCode:(NSUInteger)scanCode extended:(BOOL)extended down:(BOOL)down;

/// Types a character regardless of the server's keyboard layout.
- (void)sendUnicode:(unichar)character down:(BOOL)down;

/// Presses and releases a sequence of scan codes, e.g. Ctrl+Alt+Delete.
- (void)sendChord:(NSArray<NSNumber *> *)scanCodes;

/// Sends the current toggle state (caps lock, num lock, scroll lock) after focusing.
- (void)synchronizeToggles:(NSUInteger)toggleState;

/// Releases every key that is still held, so the remote side does not keep typing.
- (void)releaseAllKeys;

@end

NS_ASSUME_NONNULL_END
