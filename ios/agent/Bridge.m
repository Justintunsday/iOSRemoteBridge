#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreImage/CoreImage.h>
#import <objc/message.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/utsname.h>
#import <unistd.h>
#include <string.h>
#import "../common/IRBLocalPeer.h"
#import "../common/IRBValidation.h"
#import "../capture/IRBCapture.h"
#import "../input/IRBInput.h"

typedef struct {
    uint64_t started,ready,capture,render,lock,pixels,ci,jpeg,base64,json;
} IRBFrameProfile;

static NSDictionary *profileJSON(IRBFrameProfile p) {
    if(!p.ready) return @{};
    return @{@"started_us":@(p.started),@"ready_us":@(p.ready),
             @"capture_us":@(p.capture),@"render_us":@(p.render),@"lock_us":@(p.lock),
             @"pixels_us":@(p.pixels),@"ci_us":@(p.ci),@"jpeg_us":@(p.jpeg),
             @"base64_us":@(p.base64),@"json_us":@(p.json)};
}

static NSData *frameDigest(CVPixelBufferRef buffer,IRBFrameProfile *profile) {
    uint64_t started=IRBNow();
    if(CVPixelBufferGetPixelFormatType(buffer)!=kCVPixelFormatType_32BGRA||
       CVPixelBufferLockBaseAddress(buffer,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return nil;
    uint64_t locked=IRBNow();
    profile->lock=locked-started;
    size_t size[]={CVPixelBufferGetWidth(buffer),CVPixelBufferGetHeight(buffer)};
    size_t rowBytes=size[0]*4,stride=CVPixelBufferGetBytesPerRow(buffer);
    const uint8_t *row=CVPixelBufferGetBaseAddress(buffer);
    NSData *result=nil;
    if(row&&rowBytes&&size[1]&&stride>=rowBytes) {
        CC_SHA256_CTX context;
        CC_SHA256_Init(&context);
        CC_SHA256_Update(&context,size,sizeof(size));
        // Alignment padding is not part of the displayed image.
        for(size_t y=0;y<size[1];++y) CC_SHA256_Update(&context,row+y*stride,(CC_LONG)rowBytes);
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest,&context);
        result=[NSData dataWithBytes:digest length:sizeof(digest)];
    }
    profile->pixels=IRBNow()-locked;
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
    CIContext *_ci;
    BOOL _connecting,_approved,_control,_snapshotPending;
    uint64_t _session,_deadline,_snapshots,_snapshotReuses;
    uint64_t _observationVersion;
    NSData *_lastPixelDigest;
    NSString *_observation,*_publishedObservation;
    double _captureMs,_jpegMs;
    IRBFrameProfile _snapshotProfile,_guardProfile;
    dispatch_source_t _gesture;
}
- (void)status:(NSString *)state extra:(NSDictionary *)extra {
    NSMutableDictionary *result=[@{@"state":state,@"updated":@([NSDate.date timeIntervalSince1970]),
        @"scene_count":@(UIApplication.sharedApplication.connectedScenes.count),@"locked":@([self locked])} mutableCopy];
    if(extra) [result addEntriesFromDictionary:extra];
    NSString *path=IRB_DIRECTORY @"/bridge-status.json";
    [IRBJSON(result) writeToFile:path atomically:YES];
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:path error:NULL];
}
- (BOOL)locked {
    Class cls=NSClassFromString(@"SBLockScreenManager");
    SEL shared=NSSelectorFromString(@"sharedInstance"), locked=NSSelectorFromString(@"isUILocked");
    if(![cls respondsToSelector:shared]) return YES;
    id manager=((id(*)(id,SEL))objc_msgSend)(cls,shared);
    if(![manager respondsToSelector:locked]) return YES;
    return ((BOOL(*)(id,SEL))objc_msgSend)(manager,locked);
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
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        int fd=socket(AF_UNIX,SOCK_STREAM,0); struct sockaddr_un addr={0};
        addr.sun_family=AF_UNIX; strlcpy(addr.sun_path,IRB_SOCKET.fileSystemRepresentation,sizeof(addr.sun_path));
        BOOL ok=fd>=0&&connect(fd,(struct sockaddr *)&addr,sizeof(addr))==0;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_connecting=NO;
            if(!ok) { if(fd>=0) close(fd); return; }
            self->_peer=[[IRBLocalPeer alloc] initWithSocket:fd];
            __weak IRBOpenCodeBridge *weak=self;
            self->_peer.received=^(irb_header h,NSData *data) { [weak received:h data:data]; };
            self->_peer.disconnected=^{ IRBOpenCodeBridge *s=weak; if(!s) return; [s stopSession:@"daemon disconnected"]; s->_peer=nil; };
            [self->_peer start];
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
    _ci=nil;
    _lastPixelDigest=nil;
    _observation=nil;
    _publishedObservation=nil;
    [self status:@"stopped" extra:@{@"reason":reason}];
    [_peer send:IRB_STOP flags:0 pts:session data:IRBJSON(@{@"reason":reason})];
}
- (NSString *)sessionError {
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
- (NSDictionary *)info {
    struct utsname u; uname(&u);
    BOOL locked=[self locked];
    return @{@"model":[NSString stringWithUTF8String:u.machine],@"ios":UIDevice.currentDevice.systemVersion,
        @"width":@(_capture.width),@"height":@(_capture.height),@"orientation":@"natural_portrait",
        @"service":IRB_SERVICE,@"observation_supported":@YES,@"snapshot_revalidation":@YES,
        @"locked":IRBBool(locked),@"control":IRBBool(_control),
        @"input_allowed":IRBBool(_control&&!locked),@"input_status":_input.status,
        @"input_diagnostics":_input.diagnostics};
}
- (void)received:(irb_header)h data:(NSData *)data {
    if(h.type==IRB_START) {
        if(_approved||!h.pts_us) return;
        _session=h.pts_us;
        _deadline=IRBNow()+900000000ULL;
        NSString *error=[self sessionError];
        if(!error) {
            _capture=[IRBCapture new];
            if(![_capture prepareWithScale:1]) error=_capture.error?:@"capture setup failed";
        }
        if(error) {
            [self send:@{@"event":@"error",@"error":error}];
            _capture=nil;
            _session=0;
            return;
        }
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
    if(_gesture) { [self reply:r result:nil error:@"gesture or typing in progress"]; return; }
    NSString *expected=r[@"observation"];
    if(expected) {
        if(![expected isEqualToString:_publishedObservation]) {
            [self reply:r result:nil error:@"stale_observation"]; return;
        }
        // Check live pixels on the main queue immediately before starting input.
        IRBFrameProfile profile={.started=IRBNow()};
        CVPixelBufferRef buffer=[self copyObservedFrame:&profile];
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
    else if([op isEqual:@"launch_app"]) {
        NSString *bundle=r[@"bundle_id"];
        Class cls=NSClassFromString(@"LSApplicationWorkspace");
        SEL shared=NSSelectorFromString(@"defaultWorkspace"),launch=NSSelectorFromString(@"openApplicationWithBundleID:");
        if([bundle isKindOfClass:NSString.class]&&bundle.length<256&&[cls respondsToSelector:shared]) {
            id ws=((id(*)(id,SEL))objc_msgSend)(cls,shared);
            if([ws respondsToSelector:launch]) ok=((BOOL(*)(id,SEL,id))objc_msgSend)(ws,launch,bundle);
        }
    } else { [self reply:r result:nil error:@"unsupported operation"]; return; }
    [self status:@"input_result" extra:@{@"operation":op,@"submitted":@(ok),@"input_diagnostics":_input.diagnostics}];
    [self reply:r result:@{@"state":@"submitted",@"delivery_verified":@NO} error:ok?nil:@"HID unavailable, invalid arguments, unsupported ASCII, or private API refused operation"];
}
- (CVPixelBufferRef)copyObservedFrame:(IRBFrameProfile *)profile CF_RETURNS_RETAINED {
    // Sample on demand. The desktop viewer owns its own video pipeline.
    uint64_t start=IRBNow();
    CVPixelBufferRef buffer=[_capture copyFrame];
    profile->capture=IRBNow()-start;
    profile->render=buffer?_capture.lastRenderUs:0;
    NSData *digest=buffer?frameDigest(buffer,profile):nil;
    _captureMs=(IRBNow()-start)/1000.0;
    if(!digest) {
        if(buffer) CVPixelBufferRelease(buffer);
        return NULL;
    }
    if(![_lastPixelDigest isEqualToData:digest]) {
        _lastPixelDigest=digest;
        _observationVersion=MAX(_observationVersion+1,IRBNow());
        _observation=[NSString stringWithFormat:@"%016llx",(unsigned long long)_observationVersion];
    }
    return buffer;
}
- (void)replySnapshot:(NSDictionary *)request result:(NSDictionary *)result profile:(IRBFrameProfile)profile {
    uint64_t started=IRBNow();
    NSData *packet=IRBJSON(IRBReply(request,result,nil));
    profile.ready=IRBNow();
    profile.json=profile.ready-started;
    _snapshotProfile=profile;
    [_peer send:IRB_RESPONSE flags:0 pts:_session data:packet];
}
- (void)snapshot:(NSDictionary *)r {
    if(_snapshotPending) { [self reply:r result:nil error:@"snapshot busy"]; return; }
    IRBFrameProfile profile={.started=IRBNow()};
    CVPixelBufferRef buffer=[self copyObservedFrame:&profile];
    if(!buffer) { [self reply:r result:nil error:_capture.error?:@"capture unavailable"]; return; }

    NSString *observation=_observation;
    NSString *known=r[@"known_observation"];
    if([known isEqualToString:observation]&&[known isEqualToString:_publishedObservation]) {
        CVPixelBufferRelease(buffer);
        ++_snapshots;
        ++_snapshotReuses;
        _jpegMs=0;
        [self replySnapshot:r result:@{@"unchanged":@YES,@"observation":observation} profile:profile];
        return;
    }
    _snapshotPending=YES;
    if(!_ci) _ci=[CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer:@NO,kCIContextCacheIntermediates:@NO}];
    CIContext *context=_ci;
    int width=(int)CVPixelBufferGetWidth(buffer),height=(int)CVPixelBufferGetHeight(buffer);
    uint64_t session=_session;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{ @autoreleasepool {
        uint64_t started=IRBNow();
        IRBFrameProfile timing=profile;
        CIImage *image=[CIImage imageWithCVPixelBuffer:buffer];
        CGImageRef cg=[context createCGImage:image fromRect:image.extent];
        uint64_t converted=IRBNow();
        NSData *jpeg=cg?UIImageJPEGRepresentation([UIImage imageWithCGImage:cg],.65):nil;
        uint64_t compressed=IRBNow();
        if(cg) CGImageRelease(cg);
        CVPixelBufferRelease(buffer);
        uint64_t encoding=IRBNow();
        NSString *encoded=jpeg.length<=1400000?[jpeg base64EncodedStringWithOptions:0]:nil;
        uint64_t finished=IRBNow();
        timing.ci=converted-started; timing.jpeg=compressed-converted; timing.base64=finished-encoding;
        double elapsed=(finished-started)/1000.0;
        dispatch_async(dispatch_get_main_queue(),^{
            self->_snapshotPending=NO;
            if(session!=self->_session||![self checkSession]) return;
            self->_jpegMs=elapsed;
            if(!encoded.length) { [self reply:r result:nil error:@"JPEG unavailable or exceeds response limit"]; return; }
            ++self->_snapshots;
            self->_publishedObservation=observation;
            [self replySnapshot:r result:@{@"mime":@"image/jpeg",@"base64":encoded,@"width":@(width),
                 @"height":@(height),@"orientation":@"natural_portrait",@"observation":observation} profile:timing];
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
        if(![NSProcessInfo.processInfo.processName isEqual:@"SpringBoard"]) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            static IRBOpenCodeBridge *bridge; bridge=[IRBOpenCodeBridge new]; [bridge start];
        });
    }
}
