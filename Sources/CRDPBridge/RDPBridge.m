//
//  RDPBridge.m
//  DeckShell
//
//  FreeRDP plumbing. The structure follows FreeRDP's own "tfreerdp" sample client:
//  a client context with custom entry points, `gdi_init` for software rendering,
//  `BeginPaint` / `EndPaint` callbacks that copy the dirty rectangles out of the frame
//  buffer, and one thread that waits on FreeRDP's event handles.
//

#import "RDPBridge.h"

// CoreFoundation (already included by the header above) defines REFIID as a struct while winpr
// defines it as a pointer; clang treats that as a hard error. winpr's spelling is not used here,
// so give it a private name while its headers are read.
#define REFIID DeckShellWinprREFIID
// winpr also redefines several CoreFoundation macros with the same meaning.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wmacro-redefined"
#import <freerdp/client.h>
#import <freerdp/client/channels.h>
#import <freerdp/freerdp.h>
#import <freerdp/gdi/gdi.h>
#import <freerdp/input.h>
#import <freerdp/settings.h>
#import <freerdp/utils/signal.h>
#import <winpr/crt.h>
#import <winpr/synch.h>
#import <winpr/wlog.h>
#pragma clang diagnostic pop
#undef REFIID

#pragma mark - Context

/// Our context: the common client context plus a way back to the owning bridge.
typedef struct
{
	rdpClientContext common;
	__unsafe_unretained RDPBridge* bridge;
} DeckShellContext;

/// State shared with the plain C callbacks below.
@interface RDPBridge ()
{
@public
	CRITICAL_SECTION frameLock;
	CGContextRef _Nullable bitmap;   // frame buffer, guarded by `frameLock`
	CGSize bitmapSize;
	BOOL skipsCertificateVerification;
}

- (void)reportState:(RDPState)state message:(nullable NSString *)message;
- (void)reportResize;
/// Adopts a new desktop size and resizes the frame buffer.
- (void)adoptDesktopSizeWidth:(NSInteger)width height:(NSInteger)height;
@end

/// FreeRDP calls back on the session thread; everything the UI sees goes through the main queue.
static void dispatchToMain(void (^block)(void)) {
	if ([NSThread isMainThread])
		block();
	else
		dispatch_async(dispatch_get_main_queue(), block);
}

@implementation RDPConfiguration

// Explicit accessors: the Swift side sets these properties directly.
@synthesize host = _host;
@synthesize port = _port;
@synthesize username = _username;
@synthesize password = _password;
@synthesize domain = _domain;
@synthesize width = _width;
@synthesize height = _height;
@synthesize colorDepth = _colorDepth;
@synthesize skipCertificateVerification = _skipCertificateVerification;
@synthesize desktopBackground = _desktopBackground;
@synthesize fontSmoothing = _fontSmoothing;
@synthesize desktopComposition = _desktopComposition;

- (instancetype)init {
	if ((self = [super init])) {
		self.host = @"";
		self.port = 3389;
		self.username = nil;
		self.password = nil;
		self.domain = nil;
		self.width = 1280;
		self.height = 720;
		self.colorDepth = 32;
		self.skipCertificateVerification = NO;
		self.desktopBackground = YES;
		self.fontSmoothing = YES;
		self.desktopComposition = YES;
	}
	return self;
}

// `-copy` is used when the session starts, so later edits to the caller's object do not matter.
- (id)copyWithZone:(NSZone *)zone {
	WINPR_UNUSED(zone);
	RDPConfiguration* copy = [[RDPConfiguration alloc] init];
	copy.host = [self.host copy];
	copy.port = self.port;
	copy.username = [self.username copy];
	copy.password = [self.password copy];
	copy.domain = [self.domain copy];
	copy.width = self.width;
	copy.height = self.height;
	copy.colorDepth = self.colorDepth;
	copy.skipCertificateVerification = self.skipCertificateVerification;
	copy.desktopBackground = self.desktopBackground;
	copy.fontSmoothing = self.fontSmoothing;
	copy.desktopComposition = self.desktopComposition;
	return copy;
}

@end

/// FreeRDP has no user data pointer, so `ClientNew` picks the bridge that is connecting right now.
static RDPBridge* _Nullable gConnectingBridge = nil;
static CRITICAL_SECTION gConnectingLock;
static dispatch_once_t gConnectingOnce;

@implementation RDPBridge {
	rdpContext* _context;
	RDPConfiguration* _configuration;
	rdpSettings* _settings;
	NSThread* _thread;

	// Keys that are currently down on the remote side (scan codes, with the extended bit).
	NSMutableSet<NSNumber*>* _keysDown;
}

@synthesize delegate = _delegate;
@synthesize state = _state;
@synthesize width = _width;
@synthesize height = _height;

- (instancetype)initWithDelegate:(nullable id<RDPBridgeDelegate>)delegate {
	self = [super init];
	if (self) {
		_delegate = delegate;
		_state = RDPStateIdle;
		_keysDown = [NSMutableSet set];
		dispatch_once(&gConnectingOnce, ^{
			InitializeCriticalSection(&gConnectingLock);
			freerdp_handle_signals();
		});
		InitializeCriticalSection(&frameLock);
	}
	return self;
}

- (void)dealloc {
	[self disconnect];
	DeleteCriticalSection(&frameLock);
}

#pragma mark - Connection

- (void)connectWithConfiguration:(RDPConfiguration *)configuration {
	@synchronized (self) {
		if (_context)
			return;
		_configuration = [configuration copy];

		// Remember values in case the connection never comes up.
		_width = configuration.width;
		_height = configuration.height;
		_state = RDPStateConnecting;

		RDP_CLIENT_ENTRY_POINTS entryPoints;
		ZeroMemory(&entryPoints, sizeof(entryPoints));
		entryPoints.Version = RDP_CLIENT_INTERFACE_VERSION;
		entryPoints.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
		entryPoints.ContextSize = sizeof(DeckShellContext);
		entryPoints.ClientNew = clientNew;
		entryPoints.ClientFree = clientFree;
		entryPoints.ClientStart = clientStart;
		entryPoints.ClientStop = clientStop;

		EnterCriticalSection(&gConnectingLock);
		gConnectingBridge = self;
		_context = freerdp_client_context_new(&entryPoints);
		gConnectingBridge = nil;
		LeaveCriticalSection(&gConnectingLock);

		if (!_context) {
			_state = RDPStateIdle;
			[self reportState:RDPStateDisconnected message:@"Could not create the RDP client context"];
			return;
		}
		_settings = _context->settings;
		applySettings(_context->instance, configuration);
		[self reportState:RDPStateConnecting message:nil];

		_thread = [[NSThread alloc] initWithTarget:self selector:@selector(sessionThread) object:nil];
		_thread.name = @"DeckShell.RDP";
		_thread.qualityOfService = NSQualityOfServiceUserInteractive;
		[_thread start];
	}
}

static void applySettings(freerdp* instance, RDPConfiguration* configuration) {
	rdpSettings* settings = instance->context->settings;

	freerdp_settings_set_string(settings, FreeRDP_ServerHostname, configuration.host.UTF8String);
	freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, (UINT32)configuration.port);
	freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, (UINT32)MAX(640, configuration.width));
	freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, (UINT32)MAX(480, configuration.height));
	freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, (UINT32)configuration.colorDepth);
	freerdp_settings_set_uint32(settings, FreeRDP_KeyboardFunctionKey, 12);
	freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, FALSE);
	freerdp_settings_set_bool(settings, FreeRDP_AutoReconnectionEnabled, TRUE);
	freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE);

	// Experience options.
	freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, configuration.fontSmoothing);
	freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, !configuration.desktopBackground);
	freerdp_settings_set_bool(settings, FreeRDP_DisableFullWindowDrag, !configuration.desktopComposition);
	freerdp_settings_set_bool(settings, FreeRDP_DisableMenuAnims, !configuration.desktopComposition);
	freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition, configuration.desktopComposition);

	if (configuration.username.length > 0)
		freerdp_settings_set_string(settings, FreeRDP_Username, configuration.username.UTF8String);
	if (configuration.password.length > 0)
		freerdp_settings_set_string(settings, FreeRDP_Password, configuration.password.UTF8String);
	if (configuration.domain.length > 0)
		freerdp_settings_set_string(settings, FreeRDP_Domain, configuration.domain.UTF8String);

	// Hand the certificate to our callback as PEM so we can show the details.
	freerdp_settings_set_bool(settings, FreeRDP_CertificateCallbackPreferPEM, TRUE);
}

- (void)disconnect {
	@synchronized (self) {
		if (!_context)
			return;
		// Wakes the session thread, which owns the teardown.
		freerdp_abort_connect_context(_context);
	}
}

/// FreeRDP event loop. Lives until the session ends.
- (void)sessionThread {
	@autoreleasepool {
		rdpContext* context = _context;
		freerdp* instance = context->instance;
		NSString* failure = nil;

		if (!freerdp_connect(instance)) {
			const UINT32 code = freerdp_get_last_error(context);
			NSString* text = [NSString stringWithFormat:@"RDP connection failed (0x%08X)", code];
			const char* description = freerdp_get_last_error_string(code);
			if (description)
				text = [NSString stringWithFormat:@"RDP connection failed: %s", description];
			failure = text;
		} else {
			while (!freerdp_shall_disconnect_context(context)) {
				HANDLE handles[MAXIMUM_WAIT_OBJECTS] = { 0 };
				const DWORD count = freerdp_get_event_handles(context, handles, ARRAYSIZE(handles));
				if (count == 0) {
					failure = @"The RDP event loop ended unexpectedly";
					break;
				}
				// Poll: a timeout keeps us responsive to `disconnect` from the main thread.
				const DWORD status = WaitForMultipleObjects(count, handles, FALSE, 100);
				if (status == WAIT_FAILED) {
					failure = @"Waiting for an RDP event failed";
					break;
				}
				if (!freerdp_check_event_handles(context)) {
					if (freerdp_get_last_error(context) != FREERDP_ERROR_SUCCESS)
						failure = [NSString stringWithFormat:@"The RDP session was interrupted (0x%08X)", freerdp_get_last_error(context)];
					break;
				}
			}
			freerdp_disconnect(instance);
		}

		if (!failure) {
			// A clean end may still carry a reason from the server.
			const UINT32 info = freerdp_error_info(instance);
			if (info != 0) {
				const char* reason = freerdp_get_logon_error_info_data(info);
				if (reason)
					failure = [NSString stringWithFormat:@"The remote session ended: %s", reason];
			}
		}

		@synchronized (self) {
			_context = NULL;
			_settings = NULL;
			[_keysDown removeAllObjects];
		}

		EnterCriticalSection(&frameLock);
		if (bitmap) {
			CGContextRelease(bitmap);
			bitmap = NULL;
		}
		LeaveCriticalSection(&frameLock);

		[self reportState:RDPStateDisconnected message:failure ?: @"Connection closed"];
	}
}

#pragma mark - State reporting

- (void)reportState:(RDPState)state message:(nullable NSString *)message {
	_state = state;
	id<RDPBridgeDelegate> delegate = _delegate;
	dispatchToMain(^{
		if ([delegate respondsToSelector:@selector(rdpBridge:didChangeState:message:)])
			[delegate rdpBridge:self didChangeState:state message:message];
	});
}

- (void)reportResize {
	NSInteger w = _width, h = _height;
	id<RDPBridgeDelegate> delegate = _delegate;
	dispatchToMain(^{
		if ([delegate respondsToSelector:@selector(rdpBridge:didResizeToWidth:height:)])
			[delegate rdpBridge:self didResizeToWidth:w height:h];
	});
}

#pragma mark - Input

- (void)sendMouseEvent:(NSUInteger)flags x:(NSUInteger)x y:(NSUInteger)y {
	@synchronized (self) {
		if (!_context || _state != RDPStateConnected)
			return;
		_context->input->MouseEvent(_context->input, (UINT16)flags, (UINT16)x, (UINT16)y);
	}
}

- (void)sendScanCode:(NSUInteger)scanCode extended:(BOOL)extended down:(BOOL)down {
	@synchronized (self) {
		if (!_context || _state != RDPStateConnected)
			return;
		NSNumber* key = @(scanCode | (extended ? 0x10000 : 0));
		if (down) {
			if ([_keysDown containsObject:key])
				return; // auto-repeat would otherwise leave the key stuck on the server
			[_keysDown addObject:key];
		} else {
			if (![_keysDown containsObject:key])
				return;
			[_keysDown removeObject:key];
		}
		UINT16 flags = extended ? KBD_FLAGS_EXTENDED : 0;
		if (!down)
			flags |= KBD_FLAGS_RELEASE;
		_context->input->KeyboardEvent(_context->input, flags, (UINT8)(scanCode & 0xFF));
	}
}

- (void)sendUnicode:(unichar)character down:(BOOL)down {
	@synchronized (self) {
		if (!_context || _state != RDPStateConnected)
			return;
		UINT16 flags = down ? 0 : KBD_FLAGS_RELEASE;
		_context->input->UnicodeKeyboardEvent(_context->input, flags, (UINT16)character);
	}
}

- (void)sendChord:(NSArray<NSNumber*>*)scanCodes {
	for (NSNumber* code in scanCodes)
		[self sendScanCode:code.unsignedIntegerValue & 0xFFFF extended:(code.unsignedIntegerValue & 0x10000) != 0 down:YES];
	for (NSNumber* code in scanCodes.reverseObjectEnumerator)
		[self sendScanCode:code.unsignedIntegerValue & 0xFFFF extended:(code.unsignedIntegerValue & 0x10000) != 0 down:NO];
}

- (void)synchronizeToggles:(NSUInteger)toggleState {
	@synchronized (self) {
		if (!_context || _state != RDPStateConnected)
			return;
		_context->input->SynchronizeEvent(_context->input, (UINT32)toggleState);
	}
}

- (void)releaseAllKeys {
	NSArray<NSNumber*>* held;
	@synchronized (self) {
		held = [_keysDown allObjects];
	}
	for (NSNumber* code in held.reverseObjectEnumerator)
		[self sendScanCode:code.unsignedIntegerValue & 0xFFFF extended:(code.unsignedIntegerValue & 0x10000) != 0 down:NO];
}

#pragma mark - Frame buffer

/// (Re)creates the frame buffer to match the GDI surface. Callers hold `_frameLock`.
static BOOL ensureBitmap(RDPBridge* bridge, CGContextRef* bitmap, CGSize* size, NSInteger width, NSInteger height) {
	WINPR_UNUSED(bridge);
	if (*bitmap && size->width == width && size->height == height)
		return TRUE;
	if (*bitmap) {
		CGContextRelease(*bitmap);
		*bitmap = NULL;
	}
	if (width <= 0 || height <= 0)
		return FALSE;
	// FreeRDP's PIXEL_FORMAT_XRGB32 is B,G,R,pad in memory on Intel and Apple Silicon.
	CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
	*bitmap = CGBitmapContextCreate(NULL, (size_t)width, (size_t)height, 8, (size_t)width * 4, space,
	                                kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
	CGColorSpaceRelease(space);
	if (!*bitmap)
		return FALSE;
	*size = CGSizeMake((CGFloat)width, (CGFloat)height);
	CGContextSetRGBFillColor(*bitmap, 0, 0, 0, 1);
	CGContextFillRect(*bitmap, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height));
	return TRUE;
}

/// Hands a snapshot of the frame buffer to the delegate. Callers hold `frameLock`.
static void deliverFrame(RDPBridge* bridge, CGRect dirty) {
	if (CGRectIsEmpty(dirty))
		return;
	CGImageRef image = CGBitmapContextCreateImage(bridge->bitmap);
	if (!image)
		return;
	id<RDPBridgeDelegate> delegate = bridge.delegate;
	dispatch_async(dispatch_get_main_queue(), ^{
		if ([delegate respondsToSelector:@selector(rdpBridge:didUpdateFrame:dirtyRect:)])
			[delegate rdpBridge:bridge didUpdateFrame:image dirtyRect:dirty];
		CGImageRelease(image);
	});
}

#pragma mark - FreeRDP callbacks

static DeckShellContext* deckContext(rdpContext* context) { return (DeckShellContext*)context; }

static BOOL clientNew(freerdp* instance, rdpContext* context) {
	if (!instance || !context)
		return FALSE;
	DeckShellContext* deck = deckContext(context);
	deck->bridge = gConnectingBridge;
	instance->PreConnect = preConnect;
	instance->PostConnect = postConnect;
	instance->PostDisconnect = postDisconnect;
	instance->VerifyCertificateEx = verifyCertificateEx;
	instance->VerifyChangedCertificateEx = verifyChangedCertificateEx;
	instance->VerifyX509Certificate = verifyX509Certificate;
	instance->LogonErrorInfo = logonErrorInfo;
	return TRUE;
}

static void clientFree(freerdp* instance, rdpContext* context) {
	WINPR_UNUSED(instance);
	WINPR_UNUSED(context);
}

static int clientStart(rdpContext* context) {
	WINPR_UNUSED(context);
	// Load the built-in channels (display control, graphics pipeline, clipboard, ...).
	DeckShellContext* deck = deckContext(context);
	if (!freerdp_client_load_channels(context->instance))
		return -1;
	WINPR_UNUSED(deck);
	return 0;
}

static int clientStop(rdpContext* context) {
	WINPR_UNUSED(context);
	return 0;
}

static void onChannelConnected(void* context, const ChannelConnectedEventArgs* e) {
	DeckShellContext* deck = (DeckShellContext*)context;
	// The client common code sets up every built-in channel; we only sit on top of it.
	freerdp_client_OnChannelConnectedEventHandler(&deck->common, e);
}

static void onChannelDisconnected(void* context, const ChannelDisconnectedEventArgs* e) {
	DeckShellContext* deck = (DeckShellContext*)context;
	freerdp_client_OnChannelDisconnectedEventHandler(&deck->common, e);
}

static BOOL preConnect(freerdp* instance) {
	rdpContext* context = instance->context;
	if (PubSub_SubscribeChannelConnected(context->pubSub, onChannelConnected) < 0)
		return FALSE;
	if (PubSub_SubscribeChannelDisconnected(context->pubSub, onChannelDisconnected) < 0)
		return FALSE;
	return TRUE;
}

static BOOL postConnect(freerdp* instance) {
	rdpContext* context = instance->context;
	DeckShellContext* deck = deckContext(context);
	RDPBridge* bridge = deck->bridge;

	if (!gdi_init(instance, PIXEL_FORMAT_XRGB32))
		return FALSE;
	context->update->BeginPaint = beginPaint;
	context->update->EndPaint = endPaint;
	context->update->DesktopResize = desktopResize;

	NSInteger width = (NSInteger)freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
	NSInteger height = (NSInteger)freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
	[bridge adoptDesktopSizeWidth:width height:height];

	[bridge reportState:RDPStateConnected message:nil];
	[bridge reportResize];
	return TRUE;
}

static void postDisconnect(freerdp* instance) {
	rdpContext* context = instance->context;
	WINPR_UNUSED(context);
}

static BOOL beginPaint(rdpContext* context) {
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd || !gdi->primary->hdc->hwnd->invalid)
		return FALSE;
	gdi->primary->hdc->hwnd->invalid->null = TRUE;
	return TRUE;
}

/// The library finished composing a frame: copy what changed out of the GDI buffer.
static BOOL endPaint(rdpContext* context) {
	rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc)
		return TRUE;
	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (!hwnd || !hwnd->invalid || hwnd->invalid->null)
		return TRUE;

	RDPBridge* bridge = deckContext(context)->bridge;
	const NSInteger width = (NSInteger)gdi->width;
	const NSInteger height = (NSInteger)gdi->height;
	const size_t sourceStride = gdi->stride;
	const uint8_t* source = gdi->primary->_p.data;

	EnterCriticalSection(&bridge->frameLock);
	CGRect dirty = CGRectNull;
	if (source && ensureBitmap(bridge, &bridge->bitmap, &bridge->bitmapSize, width, height)) {
		uint8_t* destination = (uint8_t*)CGBitmapContextGetData(bridge->bitmap);
		const size_t destinationStride = (size_t)width * 4;
		for (INT32 i = 0; i < hwnd->ninvalid; i++) {
			const GDI_RGN rect = hwnd->cinvalid[i];
			if (rect.w <= 0 || rect.h <= 0)
				continue;
			const NSInteger left = MAX(0, (NSInteger)rect.x);
			const NSInteger top = MAX(0, (NSInteger)rect.y);
			const NSInteger right = MIN(width, (NSInteger)rect.x + rect.w);
			const NSInteger bottom = MIN(height, (NSInteger)rect.y + rect.h);
			if (right <= left || bottom <= top)
				continue;
			const size_t bytes = (size_t)(right - left) * 4;
			for (NSInteger y = top; y < bottom; y++) {
				memcpy(destination + (size_t)y * destinationStride + (size_t)left * 4,
				       source + (size_t)y * sourceStride + (size_t)left * 4, bytes);
			}
			dirty = CGRectUnion(dirty, CGRectMake(left, top, right - left, bottom - top));
		}
	}
	LeaveCriticalSection(&bridge->frameLock);
	deliverFrame(bridge, dirty);
	return TRUE;
}

static BOOL desktopResize(rdpContext* context) {
	rdpGdi* gdi = context->gdi;
	rdpSettings* settings = context->settings;
	if (!gdi_resize(gdi, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
	                freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight)))
		return FALSE;
	[deckContext(context)->bridge adoptDesktopSizeWidth:(NSInteger)gdi->width height:(NSInteger)gdi->height];
	[deckContext(context)->bridge reportResize];
	return TRUE;
}

- (void)adoptDesktopSizeWidth:(NSInteger)width height:(NSInteger)height {
	_width = width;
	_height = height;
	EnterCriticalSection(&frameLock);
	ensureBitmap(self, &bitmap, &bitmapSize, width, height);
	LeaveCriticalSection(&frameLock);
}

#pragma mark - Certificates and errors

/// Asks the delegate, if any, whether a certificate is acceptable.
static NSInteger askCertificate(RDPBridge* bridge, const char* host, const char* commonName, const char* issuer,
                                const char* fingerprint) {
	id<RDPBridgeDelegate> delegate = bridge.delegate;
	if (!delegate || ![delegate respondsToSelector:@selector(rdpBridge:acceptCertificateWithHost:commonName:issuer:fingerprint:)])
		return 0;
	return [delegate rdpBridge:bridge
	    acceptCertificateWithHost:[NSString stringWithUTF8String:host ?: ""]
	                     commonName:commonName ? [NSString stringWithUTF8String:commonName] : nil
	                         issuer:issuer ? [NSString stringWithUTF8String:issuer] : nil
	                    fingerprint:fingerprint ? [NSString stringWithUTF8String:fingerprint] : nil];
}

static DWORD verifyCertificateEx(freerdp* instance, const char* host, UINT16 port, const char* commonName,
                                 const char* subject, const char* issuer, const char* fingerprint, DWORD flags) {
	WINPR_UNUSED(instance);
	WINPR_UNUSED(port);
	WINPR_UNUSED(subject);
	WINPR_UNUSED(flags);
	RDPBridge* bridge = deckContext(instance->context)->bridge;
	if (bridge->skipsCertificateVerification)
		return 2; // session only, never stored
	return (DWORD)askCertificate(bridge, host, commonName, issuer, fingerprint);
}

static DWORD verifyChangedCertificateEx(freerdp* instance, const char* host, UINT16 port, const char* commonName,
                                        const char* subject, const char* issuer, const char* newFingerprint,
                                        const char* oldSubject, const char* oldIssuer, const char* oldFingerprint,
                                        DWORD flags) {
	WINPR_UNUSED(instance);
	WINPR_UNUSED(port);
	WINPR_UNUSED(subject);
	WINPR_UNUSED(oldSubject);
	WINPR_UNUSED(oldIssuer);
	WINPR_UNUSED(oldFingerprint);
	WINPR_UNUSED(flags);
	RDPBridge* bridge = deckContext(instance->context)->bridge;
	if (bridge->skipsCertificateVerification)
		return 2;
	return (DWORD)askCertificate(bridge, host, commonName, issuer, newFingerprint);
}

static int verifyX509Certificate(freerdp* instance, const BYTE* data, size_t length, const char* hostname,
                                 UINT16 port, DWORD flags) {
	WINPR_UNUSED(instance);
	WINPR_UNUSED(data);
	WINPR_UNUSED(length);
	WINPR_UNUSED(hostname);
	WINPR_UNUSED(port);
	WINPR_UNUSED(flags);
	// The PEM variant is answered by `verifyCertificateEx`.
	return 2;
}

static int logonErrorInfo(freerdp* instance, UINT32 data, UINT32 type) {
	RDPBridge* bridge = deckContext(instance->context)->bridge;
	const char* text = freerdp_get_logon_error_info_data(data);
	const char* kind = freerdp_get_logon_error_info_type(type);
	NSString* message = [NSString stringWithFormat:@"%s%s%s", kind ?: "", (kind && text) ? "：" : "", text ?: ""];
	id<RDPBridgeDelegate> delegate = bridge.delegate;
	dispatchToMain(^{
		if ([delegate respondsToSelector:@selector(rdpBridge:didReceiveLogonInfo:)])
			[delegate rdpBridge:bridge didReceiveLogonInfo:message];
	});
	return 1;
}

@end
