#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/utsname.h>
#import <unistd.h>
#include <string.h>
#import "../common/IRBLocalPeer.h"
#import "../common/IRBFramePixels.h"
#import "../common/IRBValidation.h"
#import "../capture/IRBCapture.h"
#import "../input/IRBInput.h"

typedef struct {
    uint64_t started,ready,capture,render,lock,pixels,image,jpeg,base64,json;
} IRBFrameProfile;

static NSDictionary *profileJSON(IRBFrameProfile p) {
    if(!p.ready) return @{};
    return @{@"started_us":@(p.started),@"ready_us":@(p.ready),
             @"capture_us":@(p.capture),@"render_us":@(p.render),@"lock_us":@(p.lock),
             @"pixels_us":@(p.pixels),@"image_us":@(p.image),@"jpeg_us":@(p.jpeg),
             @"base64_us":@(p.base64),@"json_us":@(p.json)};
}

static NSData *encodeJPEG(CVPixelBufferRef buffer,IRBFrameProfile *profile) {
    uint64_t started=IRBNow();
    if(CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return nil;
    size_t width=CVPixelBufferGetWidth(buffer),height=CVPixelBufferGetHeight(buffer);
    size_t stride=CVPixelBufferGetBytesPerRow(buffer);
    const void *pixels=CVPixelBufferGetBaseAddress(buffer);
    CGImageRef image=NULL;
    if(pixels&&width&&height&&stride>=width*4&&height<=SIZE_MAX/stride) {
        // The native BGRA capture pool has no color-space attachment.
        CGColorSpaceRef color=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGDataProviderRef provider=CGDataProviderCreateWithData(NULL,pixels,stride*height,NULL);
        if(provider&&color) image=CGImageCreate(width,height,8,32,stride,color,
            kCGBitmapByteOrder32Little|kCGImageAlphaPremultipliedFirst,provider,NULL,false,kCGRenderingIntentDefault);
        if(provider) CGDataProviderRelease(provider);
        if(color) CGColorSpaceRelease(color);
    }
    uint64_t prepared=IRBNow();
    profile->image=prepared-started;
    NSMutableData *result=image?[NSMutableData data]:nil;
    if(image) {
        CGImageDestinationRef destination=CGImageDestinationCreateWithData((__bridge CFMutableDataRef)result,CFSTR("public.jpeg"),1,NULL);
        if(destination) {
            NSDictionary *options=@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality:@0.65};
            CGImageDestinationAddImage(destination,image,(__bridge CFDictionaryRef)options);
            if(!CGImageDestinationFinalize(destination)) result=nil;
            CFRelease(destination);
        }
        CGImageRelease(image);
    }
    profile->jpeg=IRBNow()-prepared;
    // The provider borrows the pixels until the JPEG destination has been released.
    CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    return result;
}

@interface IRBOpenCodeBridge : NSObject
- (void)start;
@end
@implementation IRBOpenCodeBridge {
    IRBLocalPeer *_peer;
    IRBCapture *_capture;
    IRBInput *_input;
    BOOL _connecting,_approved,_control,_snapshotPending;
    uint64_t _session,_deadline,_snapshots,_snapshotReuses;
    uint64_t _observationVersion;
    NSMutableData *_lastPixels;
    size_t _lastPixelWidth,_lastPixelHeight;
    NSString *_observation,*_publishedObservation;
    double _captureMs,_jpegMs;
    IRBFrameProfile _snapshotProfile,_guardProfile;
    dispatch_source_t _gesture;
}
- (id)lockScreenManager {
    @try {
        Class cls=NSClassFromString(@"SBLockScreenManager");
        if(!cls) return nil;
        SEL existing=NSSelectorFromString(@"sharedInstanceIfExists");
        if([cls respondsToSelector:existing]) {
            return ((id(*)(id,SEL))objc_msgSend)(cls,existing);
        }
        SEL shared=NSSelectorFromString(@"sharedInstance");
        if([cls respondsToSelector:shared]) {
            return ((id(*)(id,SEL))objc_msgSend)(cls,shared);
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return nil;
}
- (BOOL)lockDetectionSupported {
    @try {
        Class cls=NSClassFromString(@"SBLockScreenManager");
        if(!cls) return NO;
        BOOL hasShared=[cls respondsToSelector:NSSelectorFromString(@"sharedInstanceIfExists")]||
                       [cls respondsToSelector:NSSelectorFromString(@"sharedInstance")];
        if(!hasShared) return NO;
        SEL isUILocked=NSSelectorFromString(@"isUILocked");
        return [cls instancesRespondToSelector:isUILocked];
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
}
- (BOOL)locked {
    @try {
        id manager=[self lockScreenManager];
        SEL locked=NSSelectorFromString(@"isUILocked");
        if(!manager||![manager respondsToSelector:locked]) return YES;
        return ((BOOL(*)(id,SEL))objc_msgSend)(manager,locked);
    } @catch (NSException *exception) {
        (void)exception;
        return YES;
    }
}
- (BOOL)frontmostDetectionSupported {
    @try {
        UIApplication *springboard=UIApplication.sharedApplication;
        return springboard!=nil&&[springboard respondsToSelector:NSSelectorFromString(@"_accessibilityFrontMostApplication")];
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
}
- (BOOL)hasLSAppLauncher {
    @try {
        Class cls=NSClassFromString(@"LSApplicationWorkspace");
        SEL shared=NSSelectorFromString(@"defaultWorkspace");
        SEL open=NSSelectorFromString(@"openApplicationWithBundleIdentifier:configuration:completionHandler:");
        if(!cls||![cls respondsToSelector:shared]) return NO;
        id workspace=((id(*)(id,SEL))objc_msgSend)(cls,shared);
        return workspace!=nil&&[workspace respondsToSelector:open];
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
}
- (BOOL)hasFBSAppLauncher {
    @try {
        Class cls=NSClassFromString(@"FBSSystemService");
        SEL shared=NSSelectorFromString(@"sharedService");
        SEL open=NSSelectorFromString(@"openApplication:options:withResult:");
        if(!cls||![cls respondsToSelector:shared]) return NO;
        id service=((id(*)(id,SEL))objc_msgSend)(cls,shared);
        return service!=nil&&[service respondsToSelector:open];
    } @catch (NSException *exception) {
        (void)exception;
        return NO;
    }
}
- (BOOL)launchAppSupported {
    return [self frontmostDetectionSupported]&&([self hasLSAppLauncher]||[self hasFBSAppLauncher]);
}
- (NSDictionary *)springboardDiagnostics {
    Class lockCls=NSClassFromString(@"SBLockScreenManager");
    BOOL hasSharedIfExists=lockCls&&[lockCls respondsToSelector:NSSelectorFromString(@"sharedInstanceIfExists")];
    BOOL hasShared=lockCls&&[lockCls respondsToSelector:NSSelectorFromString(@"sharedInstance")];
    BOOL hasUILocked=lockCls&&[lockCls instancesRespondToSelector:NSSelectorFromString(@"isUILocked")];
    BOOL hasLockVisible=lockCls&&[lockCls instancesRespondToSelector:NSSelectorFromString(@"isLockScreenVisible")];
    return @{
        @"lock_screen_manager_class":IRBBool(lockCls!=Nil),
        @"lock_shared_if_exists":IRBBool(hasSharedIfExists),
        @"lock_shared_instance":IRBBool(hasShared),
        @"lock_is_ui_locked_selector":IRBBool(hasUILocked),
        @"lock_is_visible_selector":IRBBool(hasLockVisible),
        @"frontmost_selector":IRBBool([self frontmostDetectionSupported]),
        @"ls_application_workspace_launcher":IRBBool([self hasLSAppLauncher]),
        @"fbs_system_service_launcher":IRBBool([self hasFBSAppLauncher])
    };
}
- (NSDictionary *)capabilities {
    BOOL captureReady=_capture?_capture.ready:[[IRBCapture probeCapabilities][@"render_display_symbol"] isEqual:@YES];
    return @{
        @"observation_supported":IRBBool(captureReady),
        @"snapshot_revalidation":IRBBool(captureReady),
        @"binary_snapshot":IRBBool(captureReady),
        @"observation_wait_supported":IRBBool(captureReady),
        @"input_supported":IRBBool(_input.touchSymbolsAvailable),
        @"direct_text_supported":IRBBool(_input.literalTextReady),
        @"launch_app_supported":IRBBool([self launchAppSupported]),
        @"lock_detection_supported":IRBBool([self lockDetectionSupported]),
        @"frontmost_detection_supported":IRBBool([self frontmostDetectionSupported])
    };
}
- (void)status:(NSString *)state extra:(NSDictionary *)extra {
    NSMutableDictionary *result=[@{
        @"state":state,
        @"updated":@([NSDate.date timeIntervalSince1970]),
        @"pid":@(getpid()),
        @"uid":@(getuid()),
        @"ios":UIDevice.currentDevice.systemVersion?:@"",
        @"ios_build":IRBKernelOSVersion(),
        @"scene_count":@(UIApplication.sharedApplication.connectedScenes.count),
        @"daemon_connected":IRBBool(_peer!=nil),
        @"locked":IRBBool([self locked]),
        @"capabilities":[self capabilities],
        @"capture_diagnostics":_capture?_capture.diagnostics:[IRBCapture probeCapabilities],
        @"input_diagnostics":_input?_input.diagnostics:@{},
        @"springboard_diagnostics":[self springboardDiagnostics],
        @"bootstrap":IRBResolveJBRootInfo(),
        @"state_dir":IRBStateDirectory()
    } mutableCopy];
    NSString *frontmost=[self frontmostBundleID];
    if(frontmost) result[@"frontmostBundleID"]=frontmost;
    if(extra) [result addEntriesFromDictionary:extra];
    NSString *path=IRBStatePath(@"bridge-status.json");
    [IRBJSON(result) writeToFile:path atomically:YES];
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:path error:NULL];
}
- (void)start {
    _input=[IRBInput new];
    [self status:@"loaded" extra:@{@"input_status":_input.status,@"input_diagnostics":_input.diagnostics}];
    [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *timer) {
        (void)timer; [self connect];
        if(self->_approved) [self checkSession];
    }];
    [self connect];
}
- (void)connect {
    if(_peer||_connecting) return; _connecting=YES;
    NSString *socketPath=IRBSocketPath();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        int fd=socket(AF_UNIX,SOCK_STREAM,0); struct sockaddr_un addr={0};
        addr.sun_family=AF_UNIX;
        BOOL pathFits=strlen(socketPath.fileSystemRepresentation)<sizeof(addr.sun_path);
        if(pathFits) strlcpy(addr.sun_path,socketPath.fileSystemRepresentation,sizeof(addr.sun_path));
        BOOL ok=fd>=0&&pathFits&&connect(fd,(struct sockaddr *)&addr,sizeof(addr))==0;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_connecting=NO;
            if(!ok) { if(fd>=0) close(fd); return; }
            self->_peer=[[IRBLocalPeer alloc] initWithSocket:fd];
            __weak IRBOpenCodeBridge *weak=self;
            self->_peer.received=^(irb_header h,NSData *data) { [weak received:h data:data]; };
            self->_peer.disconnected=^{
                IRBOpenCodeBridge *s=weak; if(!s) return;
                [s stopSession:@"daemon disconnected"];
                s->_peer=nil;
                [s status:@"daemon_disconnected" extra:nil];
            };
            [self->_peer start];
            [self status:@"daemon_connected" extra:nil];
        });
    });
}
- (void)send:(NSDictionary *)object { [_peer send:IRB_RESPONSE flags:0 pts:_session data:IRBJSON(object)]; }
- (void)reply:(NSDictionary *)request result:(id)result error:(NSString *)error {
    [self send:IRBReply(request,result,error)];
}
- (void)stopSession:(NSString *)reason {
    uint64_t session=_session;
    _session=0;
    if(!_approved) return;
    _approved=NO;
    if(_gesture) { dispatch_source_cancel(_gesture); _gesture=nil; }
    [_input releaseAll];
    _capture=nil;
    _lastPixels=nil;
    _observation=nil;
    _publishedObservation=nil;
    [self status:@"stopped" extra:@{@"reason":reason}];
    [_peer send:IRB_STOP flags:0 pts:session data:IRBJSON(@{@"reason":reason})];
}
- (NSString *)sessionError {
    if(![self lockDetectionSupported]) return @"lock state detection unavailable; refusing session fail-closed";
    if([self locked]) return @"unlock the iPhone before using OpenCode";
    if(IRBNow()>=_deadline) return @"OpenCode session expired";
    if(NSProcessInfo.processInfo.thermalState==NSProcessInfoThermalStateCritical)
        return @"critical thermal pressure";
    return nil;
}
- (BOOL)checkSession {
    if(!_approved) return NO;
    NSString *error=[self sessionError];
    if(!error) return YES;
    [self stopSession:error];
    return NO;
}
- (NSString *)frontmostBundleID {
    @try {
        UIApplication *springboard=UIApplication.sharedApplication;
        SEL frontmost=NSSelectorFromString(@"_accessibilityFrontMostApplication");
        if(!springboard||![springboard respondsToSelector:frontmost]) return nil;
        id application=((id(*)(id,SEL))objc_msgSend)(springboard,frontmost);
        if(!application) return @"com.apple.springboard";
        SEL bundle=@selector(bundleIdentifier);
        id identifier=[application respondsToSelector:bundle]?((id(*)(id,SEL))objc_msgSend)(application,bundle):nil;
        return [identifier isKindOfClass:NSString.class]?identifier:nil;
    } @catch (NSException *exception) {
        (void)exception;
        return nil;
    }
}
- (NSDictionary *)info {
    struct utsname u; memset(&u,0,sizeof(u)); uname(&u);
    BOOL locked=[self locked];
    BOOL captureReady=_capture!=nil&&_capture.ready;
    BOOL inputSupported=_input.touchSymbolsAvailable;
    BOOL directTextSupported=_input.literalTextReady;
    BOOL launchSupported=[self launchAppSupported];
    NSMutableDictionary *result=[@{
        @"model":[NSString stringWithUTF8String:u.machine],
        @"ios":UIDevice.currentDevice.systemVersion?:@"",
        @"ios_build":IRBKernelOSVersion(),
        @"width":@(_capture.width),
        @"height":@(_capture.height),
        @"orientation":@"natural_portrait",
        @"rotation":@0,
        @"service":IRB_SERVICE,
        @"observation_supported":IRBBool(captureReady),
        @"snapshot_revalidation":IRBBool(captureReady),
        @"binary_snapshot":IRBBool(captureReady),
        @"observation_wait_supported":IRBBool(captureReady),
        @"input_supported":IRBBool(inputSupported),
        @"direct_text_supported":IRBBool(directTextSupported),
        @"launch_app_supported":IRBBool(launchSupported),
        @"lock_detection_supported":IRBBool([self lockDetectionSupported]),
        @"frontmost_detection_supported":IRBBool([self frontmostDetectionSupported]),
        @"locked":IRBBool(locked),
        @"control":IRBBool(_control),
        @"input_allowed":IRBBool(_control&&!locked&&inputSupported),
        @"input_status":_input.status,
        @"input_diagnostics":_input.diagnostics,
        @"capture_diagnostics":_capture?_capture.diagnostics:[IRBCapture probeCapabilities],
        @"springboard_diagnostics":[self springboardDiagnostics]
    } mutableCopy];
    if(_capture&&!captureReady&&_capture.error) result[@"capture_error"]=_capture.error;
    NSString *frontmost=[self frontmostBundleID];
    if(frontmost) {
        result[@"frontmostBundleID"]=frontmost;
        result[@"frontmost_bundle_id"]=frontmost;
    }
    return result;
}
- (void)received:(irb_header)h data:(NSData *)data {
    if(h.type==IRB_START) {
        if(_approved||!h.pts_us) return;
        _session=h.pts_us;
        _deadline=IRBNow()+900000000ULL;
        NSString *error=[self sessionError];
        if(error) {
            [self send:@{@"event":@"error",@"error":error}];
            _capture=nil;
            _session=0;
            return;
        }
        _capture=[IRBCapture new];
        // Degrade gracefully if capture symbols/bounds are unavailable on a newer iOS:
        // keep session authorized so info reports observation_supported=false honestly.
        [_capture prepareWithScale:1];
        _control=[IRBDictionary(data)[@"control"] isEqual:@YES];
        _snapshots=0; _snapshotReuses=0; _captureMs=0; _jpegMs=0;
        _snapshotProfile=(IRBFrameProfile){0}; _guardProfile=(IRBFrameProfile){0};
        _approved=YES;
        [self status:@"paired_session_started" extra:@{@"control":IRBBool(_control)}];
        [self send:@{@"event":@"authorized",@"device":[self info]}];
        return;
    }
    if(h.pts_us!=_session||!_approved) return;
    if(h.type==IRB_STOP) { [self stopSession:@"connection ended"]; return; }
    if(h.type!=IRB_CONTROL||![self checkSession]) return;

    NSDictionary *r=IRBDictionary(data);
    NSString *op=r[@"op"];
    if(!IRBValidateMobileUseRequest(r)) {
        [self reply:r result:nil error:@"unsupported operation or invalid arguments"]; return;
    }
    if([op isEqual:@"get_device_info"]||[op isEqual:@"get_orientation"]||[op isEqual:@"get_connection_status"]) {
        [self reply:r result:[self info] error:nil]; return;
    }
    if([op isEqual:@"get_performance_stats"]) {
        NSProcessInfo *process=NSProcessInfo.processInfo;
        [self reply:r result:@{@"snapshots":@(_snapshots),@"snapshot_reuses":@(_snapshotReuses),@"capture_ms_last":@(_captureMs),
            @"jpeg_ms_last":@(_jpegMs),@"snapshot_profile":profileJSON(_snapshotProfile),@"guard_profile":profileJSON(_guardProfile),
            @"thermal_state":@(process.thermalState),
            @"low_power_mode":IRBBool(process.lowPowerModeEnabled)} error:nil]; return;
    }
    if([op isEqual:@"get_screen_frame"]) { [self snapshot:r]; return; }
    if(!_control) { [self reply:r result:nil error:@"input disabled"]; return; }
    if(_gesture) { [self reply:r result:nil error:@"input operation in progress"]; return; }
    NSString *expected=r[@"observation"];
    if(expected) {
        if(![expected isEqualToString:_publishedObservation]) {
            [self reply:r result:nil error:@"stale_observation"]; return;
        }
        if(r[@"wait_for_observation_ms"]) {
            [self waitForObservation:r expected:expected];
            return;
        }
        // Check live pixels on the main queue immediately before starting input.
        IRBFrameProfile profile={.started=IRBNow()};
        CVPixelBufferRef buffer=[self copyObservedFrame:&profile matches:NULL];
        profile.ready=IRBNow();
        _guardProfile=profile;
        if(!buffer) { [self reply:r result:nil error:@"observation_unavailable"]; return; }
        CVPixelBufferRelease(buffer);
        if(![expected isEqualToString:_observation]) {
            [self reply:r result:nil error:@"stale_observation"]; return;
        }
    }
    [self execute:r];
}
- (void)waitForObservation:(NSDictionary *)request expected:(NSString *)expected {
    uint64_t session=_session,deadline=IRBNow()+[request[@"wait_for_observation_ms"] unsignedLongLongValue]*1000;
    _gesture=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(_gesture,DISPATCH_TIME_NOW,80*NSEC_PER_MSEC,2*NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_gesture,^{
        if(session!=self->_session||![self checkSession]) return;
        BOOL matches=NO;
        NSString *error=nil;
        if(IRBNow()>=deadline||![expected isEqualToString:self->_publishedObservation]||
           ![expected isEqualToString:self->_observation]) {
            error=@"stale_observation";
        } else {
            IRBFrameProfile profile={.started=IRBNow()};
            // Wait on the original observed pixels. A probe never publishes a different frame.
            CVPixelBufferRef buffer=[self copyObservedFrame:&profile matches:&matches];
            if(!buffer) error=@"observation_unavailable";
            else {
                if(IRBNow()>=deadline) {
                    if(!matches) [self checkPixels:buffer profile:&profile matches:NULL];
                    error=@"stale_observation";
                }
                CVPixelBufferRelease(buffer);
            }
            profile.ready=IRBNow();
            self->_guardProfile=profile;
        }
        if(!matches&&!error) return;
        dispatch_source_cancel(self->_gesture); self->_gesture=nil;
        if(error) [self reply:request result:nil error:error];
        else [self execute:request];
    });
    dispatch_resume(_gesture);
}
- (void)launchApp:(NSDictionary *)request {
    NSString *bundle=request[@"bundle_id"];
    NSString *frontmost=[self frontmostBundleID];
    if(!frontmost) { [self reply:request result:nil error:@"foreground app detection unavailable"]; return; }
    if([frontmost isEqualToString:bundle]) {
        [self reply:request result:@{@"state":@"opened",@"bundle_id":bundle,@"delivery_verified":@YES} error:nil];
        return;
    }
    BOOL useLS=[self hasLSAppLauncher];
    BOOL useFBS=!useLS&&[self hasFBSAppLauncher];
    if(!useLS&&!useFBS) { [self reply:request result:nil error:@"async app launcher unavailable"]; return; }
    uint64_t session=_session,deadline=IRBNow()+3000000;
    _gesture=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(_gesture,dispatch_time(DISPATCH_TIME_NOW,60*NSEC_PER_MSEC),60*NSEC_PER_MSEC,2*NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_gesture,^{
        if(session!=self->_session||![self checkSession]) return;
        BOOL opened=[[self frontmostBundleID] isEqualToString:bundle];
        if(!opened&&IRBNow()<deadline) return;
        dispatch_source_cancel(self->_gesture); self->_gesture=nil;
        [self reply:request result:@{@"state":@"opened",@"bundle_id":bundle,@"delivery_verified":@YES}
               error:opened?nil:@"launch not confirmed; inspect the current screen before retrying"];
    });
    dispatch_resume(_gesture);
    @try {
        if(useLS) {
            Class cls=NSClassFromString(@"LSApplicationWorkspace");
            SEL shared=NSSelectorFromString(@"defaultWorkspace");
            SEL open=NSSelectorFromString(@"openApplicationWithBundleIdentifier:configuration:completionHandler:");
            id workspace=((id(*)(id,SEL))objc_msgSend)(cls,shared);
            ((void(*)(id,SEL,id,id,id))objc_msgSend)(workspace,open,bundle,nil,nil);
        } else {
            Class cls=NSClassFromString(@"FBSSystemService");
            SEL shared=NSSelectorFromString(@"sharedService");
            SEL open=NSSelectorFromString(@"openApplication:options:withResult:");
            id service=((id(*)(id,SEL))objc_msgSend)(cls,shared);
            ((void(*)(id,SEL,id,id,id))objc_msgSend)(service,open,bundle,nil,nil);
        }
    } @catch (NSException *exception) {
        (void)exception;
        if(_gesture) { dispatch_source_cancel(_gesture); _gesture=nil; }
        [self reply:request result:nil error:@"async app launcher threw an exception"];
    }
}
- (void)execute:(NSDictionary *)r {
    NSString *op=r[@"op"]; BOOL ok=NO;
    if([op isEqual:@"tap"]||[op isEqual:@"double_tap"]||[op isEqual:@"long_press"]||[op isEqual:@"swipe"]) {
        [self gesture:r]; return;
    } else if([op isEqual:@"type_text"]) {
        [self typeText:r]; return;
    } else if([op isEqual:@"insert_text"]) {
        NSString *text=r[@"text"];
        if(!IRBValidLiteralText(text)) {
            [self reply:r result:nil error:@"insert_text requires valid Unicode (maximum 1024 UTF-16 code units)"]; return;
        }
        ok=[_input insertText:text];
        [self reply:r result:@{@"state":text.length?@"submitted":@"no_op",@"backend":@"IOHIDUnicode/UTF16LE",
            @"utf16_units":@(text.length),@"delivery_verified":@NO}
            error:ok?nil:@"literal Unicode input unavailable; no keyboard fallback was attempted"];
        return;
    } else if([op isEqual:@"press_home"]) ok=[_input button:@"home"];
    else if([op isEqual:@"launch_app"]) { [self launchApp:r]; return; }
    else { [self reply:r result:nil error:@"unsupported operation"]; return; }
    [self status:@"input_result" extra:@{@"operation":op,@"submitted":@(ok),@"input_diagnostics":_input.diagnostics}];
    [self reply:r result:@{@"state":@"submitted",@"delivery_verified":@NO} error:ok?nil:@"HID unavailable, invalid arguments, unsupported ASCII, or private API refused operation"];
}
- (BOOL)checkPixels:(CVPixelBufferRef)buffer profile:(IRBFrameProfile *)profile matches:(BOOL *)matches {
    uint64_t start=IRBNow();
    if(CVPixelBufferGetPixelFormatType(buffer)!=kCVPixelFormatType_32BGRA||
       CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return NO;
    uint64_t locked=IRBNow();
    profile->lock=locked-start;
    size_t width=CVPixelBufferGetWidth(buffer),height=CVPixelBufferGetHeight(buffer);
    size_t rowBytes=width*4,stride=CVPixelBufferGetBytesPerRow(buffer);
    const uint8_t *pixels=CVPixelBufferGetBaseAddress(buffer);
    BOOL valid=pixels&&rowBytes&&height&&stride>=rowBytes&&height<=SIZE_MAX/stride;
    BOOL comparable=_lastPixels&&width==_lastPixelWidth&&height==_lastPixelHeight;
    if(matches) {
        *matches=valid&&comparable&&IRBEqualPixels(pixels,stride,_lastPixels.bytes,rowBytes,height);
    } else if(valid) {
        if(!comparable) {
            _lastPixels=[NSMutableData dataWithLength:rowBytes*height];
            _lastPixelWidth=width;
            _lastPixelHeight=height;
        }
        valid=_lastPixels.mutableBytes!=NULL;
        if(valid&&!IRBCompareAndSavePixels(pixels,stride,_lastPixels.mutableBytes,rowBytes,height,comparable)) {
            _observationVersion=MAX(_observationVersion+1,IRBNow());
            _observation=[NSString stringWithFormat:@"%016llx",(unsigned long long)_observationVersion];
        }
    }
    profile->pixels=IRBNow()-locked;
    CVPixelBufferUnlockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly);
    return valid;
}
- (CVPixelBufferRef)copyObservedFrame:(IRBFrameProfile *)profile matches:(BOOL *)matches CF_RETURNS_RETAINED {
    // Sample on demand. The desktop viewer owns its own video pipeline.
    uint64_t start=IRBNow();
    CVPixelBufferRef buffer=[_capture copyFrame];
    profile->capture=IRBNow()-start;
    profile->render=buffer?_capture.lastRenderUs:0;
    BOOL observed=buffer&&[self checkPixels:buffer profile:profile matches:matches];
    _captureMs=(IRBNow()-start)/1000.0;
    if(!observed) {
        if(buffer) CVPixelBufferRelease(buffer);
        return NULL;
    }
    return buffer;
}
- (void)replySnapshot:(NSDictionary *)request result:(NSDictionary *)result jpeg:(NSData *)jpeg profile:(IRBFrameProfile)profile {
    uint64_t started=IRBNow();
    NSData *packet=IRBJSON(IRBReply(request,result,nil));
    if(jpeg) {
        uint8_t prefix[4]; irb_put32(prefix,(uint32_t)packet.length);
        NSMutableData *binary=[NSMutableData dataWithCapacity:sizeof(prefix)+packet.length+jpeg.length];
        [binary appendBytes:prefix length:sizeof(prefix)];
        [binary appendData:packet];
        [binary appendData:jpeg];
        packet=binary;
    }
    profile.ready=IRBNow();
    profile.json=profile.ready-started;
    _snapshotProfile=profile;
    [_peer send:IRB_RESPONSE flags:jpeg?IRB_BINARY_JPEG:0 pts:_session data:packet];
}
- (void)snapshot:(NSDictionary *)r {
    if(_snapshotPending) { [self reply:r result:nil error:@"snapshot busy"]; return; }
    IRBFrameProfile profile={.started=IRBNow()};
    CVPixelBufferRef buffer=[self copyObservedFrame:&profile matches:NULL];
    if(!buffer) { [self reply:r result:nil error:_capture.error?:@"capture unavailable"]; return; }

    NSString *observation=_observation;
    NSString *known=r[@"known_observation"];
    if([known isEqualToString:observation]&&[known isEqualToString:_publishedObservation]) {
        CVPixelBufferRelease(buffer);
        ++_snapshots;
        ++_snapshotReuses;
        _jpegMs=0;
        [self replySnapshot:r result:@{@"unchanged":@YES,@"observation":observation} jpeg:nil profile:profile];
        return;
    }
    _snapshotPending=YES;
    BOOL binary=[r[@"jpeg_binary"] isEqual:@YES];
    int width=(int)CVPixelBufferGetWidth(buffer),height=(int)CVPixelBufferGetHeight(buffer);
    uint64_t session=_session;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{ @autoreleasepool {
        uint64_t started=IRBNow();
        IRBFrameProfile timing=profile;
        NSData *jpeg=encodeJPEG(buffer,&timing);
        CVPixelBufferRelease(buffer);
        uint64_t encoding=IRBNow();
        BOOL valid=jpeg.length>0&&jpeg.length<=1400000;
        NSString *encoded=valid&&!binary?[jpeg base64EncodedStringWithOptions:0]:nil;
        uint64_t finished=IRBNow();
        timing.base64=binary?0:finished-encoding;
        double elapsed=(finished-started)/1000.0;
        dispatch_async(dispatch_get_main_queue(),^{
            self->_snapshotPending=NO;
            if(session!=self->_session||![self checkSession]) return;
            self->_jpegMs=elapsed;
            if(!valid||(!binary&&!encoded.length)) { [self reply:r result:nil error:@"JPEG unavailable or exceeds response limit"]; return; }
            ++self->_snapshots;
            self->_publishedObservation=observation;
            NSMutableDictionary *result=[@{@"mime":@"image/jpeg",@"width":@(width),@"height":@(height),
                 @"orientation":@"natural_portrait",@"rotation":@0,@"observation":observation} mutableCopy];
            if(encoded) result[@"base64"]=encoded;
            [self replySnapshot:r result:result jpeg:binary?jpeg:nil profile:timing];
        });
    }});
}
- (void)typeText:(NSDictionary *)r {
    NSString *text=r[@"text"];
    if(![text isKindOfClass:NSString.class]||![_input supportsText:text]||!_input.ready) {
        [self reply:r result:nil error:@"text requires supported US-layout ASCII (maximum 1024 characters) and ready HID"]; return;
    }
    if(!text.length) { [self reply:r result:@{} error:nil]; return; }
    uint64_t session=_session;
    __block NSUInteger index=0;
    _gesture=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(_gesture,DISPATCH_TIME_NOW,10*NSEC_PER_MSEC,NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_gesture,^{
        if(session!=self->_session||![self checkSession]) return;
        BOOL ok=[self->_input typeASCII:[text substringWithRange:NSMakeRange(index++,1)]];
        if(!ok||index>=text.length) {
            dispatch_source_cancel(self->_gesture); self->_gesture=nil;
            if(!ok) [self->_input releaseAll];
            [self reply:r result:@{@"state":@"completed",@"delivery_verified":@NO} error:ok?nil:@"HID text injection failed"];
        }
    }); dispatch_resume(_gesture);
}
- (void)gesture:(NSDictionary *)r {
    NSString *op=r[@"op"]; BOOL swipe=[op isEqual:@"swipe"],twice=[op isEqual:@"double_tap"];
    double x=IRBReal(r[@"x"]),y=IRBReal(r[@"y"]);
    double x2=swipe?IRBReal(r[@"to_x"]):x,y2=swipe?IRBReal(r[@"to_y"]):y;
    double duration=([op isEqual:@"long_press"]||swipe)?IRBReal(r[@"duration_ms"])/1000.:.06;
    double unusedX,unusedY;
    if(![r[@"x"] isKindOfClass:NSNumber.class]||![r[@"y"] isKindOfClass:NSNumber.class]||
       (swipe&&(![r[@"to_x"] isKindOfClass:NSNumber.class]||![r[@"to_y"] isKindOfClass:NSNumber.class]))||
       !irb_unrotate(x,y,0,&unusedX,&unusedY)||!irb_unrotate(x2,y2,0,&unusedX,&unusedY)||
       !isfinite(duration)||duration<.04||duration>5||![_input touch:0 phase:0 x:x y:y]) {
        [self reply:r result:nil error:@"invalid gesture or HID not ready"]; return;
    }
    uint64_t session=_session,start=IRBNow(); __block BOOL lifted=NO,second=NO;
    _gesture=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(_gesture,dispatch_time(DISPATCH_TIME_NOW,16*NSEC_PER_MSEC),16*NSEC_PER_MSEC,NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_gesture,^{
        if(session!=self->_session||![self checkSession]) return;
        double t=(IRBNow()-start)/1000000.;
        if(swipe&&t<duration) [self->_input touch:0 phase:1 x:x+(x2-x)*t/duration y:y+(y2-y)*t/duration];
        if(t>=duration&&!lifted) { [self->_input touch:0 phase:2 x:x2 y:y2]; lifted=YES; }
        if(twice&&t>=.16&&!second) { [self->_input touch:0 phase:0 x:x y:y]; second=YES; }
        if(twice&&t>=.22) [self->_input touch:0 phase:2 x:x y:y];
        if(t>=(twice?.22:duration)) {
            dispatch_source_cancel(self->_gesture); self->_gesture=nil;
            [self reply:r result:@{@"state":@"completed",@"delivery_verified":@NO} error:nil];
        }
    }); dispatch_resume(_gesture);
}
@end
__attribute__((constructor)) static void loadBridge(void) {
    @autoreleasepool {
        @try {
            if(![NSProcessInfo.processInfo.processName isEqual:@"SpringBoard"]) return;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC),dispatch_get_main_queue(),^{
                @try {
                    static IRBOpenCodeBridge *bridge; bridge=[IRBOpenCodeBridge new]; [bridge start];
                } @catch (NSException *exception) {
                    NSLog(@"[IRB] OpenCode SpringBoard bridge suppressed startup exception: %@",exception);
                }
            });
        } @catch (NSException *exception) {
            NSLog(@"[IRB] OpenCode SpringBoard bridge suppressed constructor exception: %@",exception);
        }
    }
}

