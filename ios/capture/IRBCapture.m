// Capture approach informed by ScreenMirror (MIT), see THIRD_PARTY_NOTICES.md.
#import "IRBCapture.h"
#import "../common/IRBCommon.h"
#import <IOSurface/IOSurfaceRef.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <mach/mach.h>
#import <CoreImage/CoreImage.h>
#include <time.h>
// Historical/independent callers declare a void return; do not fabricate a
// kern_return_t success value from the return register of this private API.
typedef void (*RenderDisplay)(mach_port_t,CFStringRef,IOSurfaceRef,int,int);

static void *openQuartzCore(void) {
    void *lib=dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore",RTLD_LAZY|RTLD_NOLOAD);
    if(!lib) lib=dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore",RTLD_NOW);
    return lib;
}

static CGSize resolveDisplayBounds(void) {
    @try {
        UIScreen *mainScreen=UIScreen.mainScreen;
        if(mainScreen) {
            CGSize s=mainScreen.nativeBounds.size;
            if(isfinite(s.width)&&isfinite(s.height)&&s.width>=2&&s.height>=2) return s;
        }
        UIApplication *app=UIApplication.sharedApplication;
        if(app&&[app respondsToSelector:@selector(connectedScenes)]) {
            for(UIScene *scene in app.connectedScenes) {
                if([scene isKindOfClass:UIWindowScene.class]) {
                    UIScreen *screen=((UIWindowScene *)scene).screen;
                    if(screen) {
                        CGSize s=screen.nativeBounds.size;
                        if(isfinite(s.width)&&isfinite(s.height)&&s.width>=2&&s.height>=2) return s;
                    }
                }
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return CGSizeZero;
}

@implementation IRBCapture {
    RenderDisplay _render;
    CVPixelBufferPoolRef _pool;
    CVPixelBufferPoolRef _scaledPool;
    CIContext *_ci;
    int _nativeWidth,_nativeHeight;
    NSString *_displayName;
    BOOL _ready;
    BOOL _caDisplayResolved;
}
+ (NSDictionary *)probeCapabilities {
    void *lib=openQuartzCore();
    BOOL hasRender=lib&&dlsym(lib,"CARenderServerRenderDisplay")!=NULL;
    BOOL hasCADisplay=NO;
    BOOL hasCADisplayName=NO;
    @try {
        Class displayClass=NSClassFromString(@"CADisplay");
        SEL mainSel=NSSelectorFromString(@"mainDisplay");
        SEL nameSel=NSSelectorFromString(@"name");
        if(displayClass&&[displayClass respondsToSelector:mainSel]) {
            hasCADisplay=YES;
            id display=((id(*)(id,SEL))objc_msgSend)(displayClass,mainSel);
            if(display&&[display respondsToSelector:nameSel]) hasCADisplayName=YES;
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    CGSize bounds=resolveDisplayBounds();
    BOOL hasBounds=bounds.width>=2&&bounds.height>=2;
    return @{
        @"quartzcore_loaded":IRBBool(lib!=NULL),
        @"render_display_symbol":IRBBool(hasRender),
        @"ca_display_class":IRBBool(hasCADisplay),
        @"ca_display_name_selector":IRBBool(hasCADisplayName),
        @"display_bounds_available":IRBBool(hasBounds),
        @"display_width":@((int)bounds.width),
        @"display_height":@((int)bounds.height)
    };
}
- (BOOL)ready { return _ready; }
- (NSDictionary *)diagnostics {
    NSMutableDictionary *d=[[IRBCapture probeCapabilities] mutableCopy];
    d[@"ready"]=IRBBool(_ready);
    d[@"display_name"]=_displayName?:@"";
    d[@"ca_display_resolved"]=IRBBool(_caDisplayResolved);
    d[@"width"]=@(_width);
    d[@"height"]=@(_height);
    if(_error) d[@"error"]=_error;
    return d;
}
- (BOOL)prepareWithScale:(double)scale {
    _ready=NO;
    _error=nil;
    _caDisplayResolved=NO;
    if(!isfinite(scale)||scale<.25||scale>1) { _error=@"invalid capture scale"; return NO; }
    if(_pool) { CVPixelBufferPoolRelease(_pool); _pool=NULL; }
    if(_scaledPool) { CVPixelBufferPoolRelease(_scaledPool); _scaledPool=NULL; }
    void *lib=openQuartzCore();
    _render=lib?(RenderDisplay)dlsym(lib,"CARenderServerRenderDisplay"):NULL;
    if(!_render) { _error=@"CARenderServerRenderDisplay unavailable"; return NO; }
    _displayName=@"LCD";
    @try {
        Class displayClass=NSClassFromString(@"CADisplay");
        SEL main=NSSelectorFromString(@"mainDisplay"),name=NSSelectorFromString(@"name");
        if(displayClass&&[displayClass respondsToSelector:main]) {
            id display=((id(*)(id,SEL))objc_msgSend)(displayClass,main);
            if(display&&[display respondsToSelector:name]) {
                id resolved=((id(*)(id,SEL))objc_msgSend)(display,name);
                if([resolved isKindOfClass:NSString.class]&&[resolved length]) {
                    _displayName=resolved;
                    _caDisplayResolved=YES;
                }
            }
        }
    } @catch (NSException *exception) {
        (void)exception;
    }
    CGSize s=resolveDisplayBounds();
    _nativeWidth=(int)s.width; _nativeHeight=(int)s.height;
    if(_nativeWidth<2||_nativeHeight<2) { _error=@"display bounds unavailable"; return NO; }
    _width=MAX(2,((int)llround(s.width*scale))&~1);
    _height=MAX(2,((int)llround(s.height*scale))&~1);
    NSMutableDictionary *attrs=[@{(id)kCVPixelBufferWidthKey:@(_nativeWidth), (id)kCVPixelBufferHeightKey:@(_nativeHeight),
        (id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferBytesPerRowAlignmentKey:@64} mutableCopy];
    CVReturn r=CVPixelBufferPoolCreate(NULL,(__bridge CFDictionaryRef)@{(id)kCVPixelBufferPoolMinimumBufferCountKey:@4},
                                      (__bridge CFDictionaryRef)attrs,&_pool);
    if(r) _error=[NSString stringWithFormat:@"pixel pool: %d",r];
    if(!r&&(_width!=_nativeWidth||_height!=_nativeHeight)) {
        attrs[(id)kCVPixelBufferWidthKey]=@(_width); attrs[(id)kCVPixelBufferHeightKey]=@(_height);
        r=CVPixelBufferPoolCreate(NULL,NULL,(__bridge CFDictionaryRef)attrs,&_scaledPool);
        _ci=[CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer:@NO,kCIContextCacheIntermediates:@NO}];
        if(r||!_ci) { _error=@"GPU scaling resources unavailable"; return NO; }
    }
    _ready=(r==kCVReturnSuccess&&_pool!=NULL&&_render!=NULL);
    return _ready;
}
- (CVPixelBufferRef)copyFrame {
    if(!_ready||!_pool||!_render||!_displayName.length) return NULL;
    CVPixelBufferRef pb=NULL;
    // Two encoder submissions, one retained snapshot and one capture target.
    NSDictionary *aux=@{(id)kCVPixelBufferPoolAllocationThresholdKey:@4};
    if(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL,_pool,(__bridge CFDictionaryRef)aux,&pb)) return NULL;
    IOSurfaceRef surface=CVPixelBufferGetIOSurface(pb);
    if(!surface) { _error=@"pixel buffer has no IOSurface"; CVPixelBufferRelease(pb); return NULL; }
    uint64_t rendered=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    _render(MACH_PORT_NULL,(__bridge CFStringRef)_displayName,surface,0,0);
    _lastRenderUs=(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)-rendered)/1000;
    /* No screenshot fallback, black-frame substitution, secure-layer flags or
       protected-content entitlements. A symbol resolving does not verify pixels. */
    if(!_scaledPool) return pb;
    CVPixelBufferRef scaled=NULL;
    if(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(NULL,_scaledPool,(__bridge CFDictionaryRef)aux,&scaled)) {
        CVPixelBufferRelease(pb); return NULL;
    }
    CIImage *image=[[CIImage imageWithCVPixelBuffer:pb] imageByApplyingTransform:
        CGAffineTransformMakeScale((CGFloat)_width/_nativeWidth,(CGFloat)_height/_nativeHeight)];
    [_ci render:image toCVPixelBuffer:scaled];
    CVPixelBufferRelease(pb); return scaled;
}
- (void)dealloc { if(_pool) CVPixelBufferPoolRelease(_pool); if(_scaledPool) CVPixelBufferPoolRelease(_scaledPool); }
@end

