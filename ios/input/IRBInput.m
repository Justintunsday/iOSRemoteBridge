// IOHID declarations/dispatch pattern informed by ScreenMirror (MIT).
// No ZXTouch GPL implementation is incorporated. See THIRD_PARTY_NOTICES.md.
#import "IRBInput.h"
#import "../common/IRBCommon.h"
#import "../common/IRBText.h"
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
typedef CFTypeRef Event;
typedef CFTypeRef Client;
typedef double HIDFloat;
typedef void (*EventCallback)(void *,void *,void *,Event);
typedef Client (*CreateClient)(CFAllocatorRef);
typedef void (*Dispatch)(Client,Event);
typedef Event (*Digitizer)(CFAllocatorRef,uint64_t,uint32_t,uint32_t,uint32_t,uint32_t,uint32_t,
                         HIDFloat,HIDFloat,HIDFloat,HIDFloat,HIDFloat,Boolean,Boolean,uint32_t);
typedef Event (*Finger)(CFAllocatorRef,uint64_t,uint32_t,uint32_t,uint32_t,HIDFloat,HIDFloat,HIDFloat,
                       HIDFloat,HIDFloat,Boolean,Boolean,uint32_t);
typedef Event (*Keyboard)(CFAllocatorRef,uint64_t,uint32_t,uint32_t,Boolean,uint32_t);
// Unicode C ABI cross-checked with witchan/ios-mcp (MIT); see notices.
typedef Event (*Unicode)(CFAllocatorRef,uint64_t,const uint8_t *,uint32_t,uint32_t,uint32_t);
typedef void (*SetInt)(Event,uint32_t,CFIndex);
typedef void (*SetFloat)(Event,uint32_t,HIDFloat);
typedef void (*SetSender)(Event,uint64_t);
typedef uint64_t (*GetSender)(Event);
typedef uint32_t (*GetType)(Event);
typedef void (*Append)(Event,Event,uint32_t);
typedef void (*Schedule)(Client,CFRunLoopRef,CFStringRef);
typedef void (*Register)(Client,EventCallback,void *,void *);
@interface IRBInput ()
- (void)observe:(Event)event;
@end
@implementation IRBInput {
    Client _client,_monitor;
    Dispatch _dispatch; Digitizer _digitizer; Finger _finger; Keyboard _keyboard; Unicode _unicode;
    SetInt _setInt; SetSender _setSender; GetSender _getSender; GetType _getType; Append _append;
    SetFloat _setFloat;
    uint64_t _sender;
    uint64_t _touchReports,_keyReports,_textReports;
    BOOL _down[10],_keys[256]; CGPoint _positions[10];
    BOOL _bksDigitizerInfoAvailable;
}
static void observed(void *target,void *ref,void *service,Event event) {
    (void)ref; (void)service;
    if(!target||!event) return;
    [(__bridge IRBInput *)target observe:event];
}
- (instancetype)init {
    if((self=[super init])) {
        void *bks=dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",RTLD_LAZY|RTLD_NOLOAD);
        if(!bks) bks=dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices",RTLD_LAZY|RTLD_LOCAL);
        _bksDigitizerInfoAvailable=bks&&dlsym(bks,"BKSHIDEventSetDigitizerInfo")!=NULL;

        void *h=dlopen("/System/Library/Frameworks/IOKit.framework/IOKit",RTLD_LAZY|RTLD_NOLOAD);
        if(!h) h=dlopen("/System/Library/Frameworks/IOKit.framework/IOKit",RTLD_NOW);
        if(!h) h=dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit",RTLD_NOW);
        if(!h) return self;
#define RESOLVE(type,name) (type)dlsym(h,name)
        CreateClient create=RESOLVE(CreateClient,"IOHIDEventSystemClientCreate");
        _dispatch=RESOLVE(Dispatch,"IOHIDEventSystemClientDispatchEvent");
        _digitizer=RESOLVE(Digitizer,"IOHIDEventCreateDigitizerEvent");
        _finger=RESOLVE(Finger,"IOHIDEventCreateDigitizerFingerEvent");
        _keyboard=RESOLVE(Keyboard,"IOHIDEventCreateKeyboardEvent");
        _unicode=RESOLVE(Unicode,"IOHIDEventCreateUnicodeEvent");
        _append=RESOLVE(Append,"IOHIDEventAppendEvent");
        _setInt=RESOLVE(SetInt,"IOHIDEventSetIntegerValue");
        _setFloat=RESOLVE(SetFloat,"IOHIDEventSetFloatValue");
        _setSender=RESOLVE(SetSender,"IOHIDEventSetSenderID");
        _getSender=RESOLVE(GetSender,"IOHIDEventGetSenderID");
        _getType=RESOLVE(GetType,"IOHIDEventGetType");
        Schedule schedule=RESOLVE(Schedule,"IOHIDEventSystemClientScheduleWithRunLoop");
        Register reg=RESOLVE(Register,"IOHIDEventSystemClientRegisterEventCallback");
        if(create) { _client=create(kCFAllocatorDefault); _monitor=create(kCFAllocatorDefault); }
        if(_monitor&&schedule&&reg&&_getSender&&_getType) {
            reg(_monitor,observed,(__bridge void *)self,NULL);
            schedule(_monitor,CFRunLoopGetMain(),kCFRunLoopCommonModes);
        }
#undef RESOLVE
    } return self;
}
- (void)observe:(Event)e {
    if(!e||!_getType||!_getSender) return;
    if(!_sender&&_getType(e)==11) _sender=_getSender(e); // kIOHIDEventTypeDigitizer
}
- (BOOL)touchSymbolsAvailable { return _client&&_dispatch&&_digitizer&&_finger&&_append&&_setInt&&_setSender; }
- (BOOL)ready { return self.touchSymbolsAvailable&&_sender!=0; }
- (BOOL)literalTextReady { return _client&&_dispatch&&_unicode; }
- (NSString *)status {
    if(!self.touchSymbolsAvailable) return @"IOHID digitizer symbols unavailable";
    return self.ready?@"symbols resolved; delivery unverified":@"waiting for a physical touchscreen event to observe sender ID";
}
- (NSDictionary *)diagnostics {
    UIApplication *app=UIApplication.sharedApplication;
    BOOL hasHome=app&&([app respondsToSelector:NSSelectorFromString(@"_simulateHomeButtonPress")]||
                       [app respondsToSelector:NSSelectorFromString(@"_simulateHomeButtonPressWithCompletion:")]);
    BOOL hasSwitcher=app&&[app respondsToSelector:NSSelectorFromString(@"_handleOpenAppSwitcherShortcut:")];
    Class ccCls=NSClassFromString(@"SBControlCenterController");
    BOOL hasControlCenter=ccCls!=Nil&&[ccCls respondsToSelector:NSSelectorFromString(@"sharedInstance")];
    return @{@"dispatch_client":IRBBool(_client!=NULL),@"monitor_client":IRBBool(_monitor!=NULL),
        @"touch_symbols_available":IRBBool(self.touchSymbolsAvailable),
        @"touch_ready":IRBBool(self.ready),@"sender_observed":IRBBool(_sender!=0),
        @"digitizer_symbol":IRBBool(_digitizer!=NULL),@"finger_symbol":IRBBool(_finger!=NULL),
        @"keyboard_symbol":IRBBool(_keyboard!=NULL),@"unicode_symbol":IRBBool(_unicode!=NULL),
        @"bks_digitizer_info_symbol":IRBBool(_bksDigitizerInfoAvailable),
        @"literal_text_ready":IRBBool(self.literalTextReady),@"literal_text_backend":@"IOHIDUnicode/UTF16LE",
        @"touch_reports_submitted":@(_touchReports),@"key_reports_submitted":@(_keyReports),
        @"text_reports_submitted":@(_textReports),
        @"home_selector":IRBBool(hasHome),
        @"switcher_selector":IRBBool(hasSwitcher),
        @"control_center_selector":IRBBool(hasControlCenter)};
}
- (BOOL)touch:(int)index phase:(int)phase x:(double)x y:(double)y {
    if(!self.ready||index<0||index>=10||phase<0||phase>2||!isfinite(x)||!isfinite(y)||x<0||x>1||y<0||y>1) return NO;
    if((phase==0&&_down[index])||(phase!=0&&!_down[index])) return NO;
    BOOL next=phase!=2, was=_down[index];
    _positions[index]=CGPointMake(x,y); _down[index]=next;
    BOOL any=NO; for(int i=0;i<10;++i) any|=_down[i];
    uint32_t mask=phase==1?4:3,handMask=phase==1?4:(3|0x20); uint64_t now=mach_absolute_time();
    Event parent=_digitizer(NULL,now,3,0,0,handMask,0,0,0,0,0,0,any,any,0);
    if(!parent) { _down[index]=was; return NO; }
    _setInt(parent,0xb0019,1); _setSender(parent,_sender);
    BOOL ok=YES;
    for(int i=0;i<10;++i) if(_down[i]||i==index) {
        CGPoint p=_positions[i]; BOOL active=_down[i];
        Event child=_finger(NULL,now,(uint32_t)i+1,(uint32_t)i+2,i==index?mask:0,
                            p.x,p.y,0,active?0.5:0,0,active,active,0);
        if(!child) { ok=NO; break; }
        if(_setFloat) { _setFloat(child,0xb0014,.04); _setFloat(child,0xb0015,.04); }
        _append(parent,child,0); CFRelease(child);
    }
    // Appending children can update the collection fields. Restore the final
    // aggregate state, including the identity transition for a down/up.
    _setInt(parent,0xb0007,handMask);
    _setInt(parent,0xb0008,any); _setInt(parent,0xb0009,any);
    if(ok) { _dispatch(_client,parent); ++_touchReports; } else _down[index]=was;
    CFRelease(parent); return ok;
}
- (BOOL)sendKey:(uint16_t)usage page:(uint16_t)page down:(BOOL)down {
    if(!_client||!_dispatch||!_keyboard) return NO;
    Event e=_keyboard(NULL,mach_absolute_time(),page,usage,down,0);
    if(!e) return NO;
    // A touch-panel sender does not identify a hardware keyboard.
    if(page==12&&_setSender&&_sender) _setSender(e,_sender);
    _dispatch(_client,e); ++_keyReports; CFRelease(e); return YES;
}
- (BOOL)key:(uint16_t)usage down:(BOOL)down {
    if(usage<4||usage>231) return NO;
    if(!down&&!_keys[usage]) return YES; // Idempotent cleanup must not activate a newly focused prompt.
    if([self sendKey:usage page:7 down:down]) { _keys[usage]=down; return YES; } return NO;
}
- (BOOL)button:(NSString *)button {
    if([button isEqual:@"home"]) {
        @try {
            id app=UIApplication.sharedApplication;
            if(app) {
                SEL home=NSSelectorFromString(@"_simulateHomeButtonPress");
                if([app respondsToSelector:home]) { ((void(*)(id,SEL))objc_msgSend)(app,home); return YES; }
                home=NSSelectorFromString(@"_simulateHomeButtonPressWithCompletion:");
                if([app respondsToSelector:home]) { ((void(*)(id,SEL,id))objc_msgSend)(app,home,nil); return YES; }
            }
        } @catch (NSException *exception) {
            (void)exception;
        }
    }
    uint16_t usage=0;
    if([button isEqual:@"home"]) usage=0x40;
    else if([button isEqual:@"volume_up"]) usage=0xe9;
    else if([button isEqual:@"volume_down"]) usage=0xea;
    if(!usage) return NO;
    return [self sendKey:usage page:12 down:YES]&&[self sendKey:usage page:12 down:NO];
}
- (BOOL)openAppSwitcher {
    @try {
        id app=UIApplication.sharedApplication;
        SEL open=NSSelectorFromString(@"_handleOpenAppSwitcherShortcut:");
        if(!app||![app respondsToSelector:open]) return NO;
        ((void(*)(id,SEL,id))objc_msgSend)(app,open,nil); return YES;
    } @catch (NSException *exception) {
        (void)exception; return NO;
    }
}
- (BOOL)openControlCenter {
    @try {
        Class cls=NSClassFromString(@"SBControlCenterController");
        SEL shared=NSSelectorFromString(@"sharedInstance");
        if(!cls||![cls respondsToSelector:shared]) return NO;
        id controller=((id(*)(id,SEL))objc_msgSend)(cls,shared);
        if(!controller) return NO;
        SEL present=NSSelectorFromString(@"presentAnimated:completion:");
        if([controller respondsToSelector:present]) { ((void(*)(id,SEL,BOOL,id))objc_msgSend)(controller,present,YES,nil); return YES; }
        present=NSSelectorFromString(@"presentAnimated:");
        if([controller respondsToSelector:present]) { ((void(*)(id,SEL,BOOL))objc_msgSend)(controller,present,YES); return YES; }
    } @catch (NSException *exception) {
        (void)exception;
    }
    return NO;
}
- (void)releaseKeys {
    for(int i=4;i<256;++i) if(_keys[i]) [self key:(uint16_t)i down:NO];
}
static uint16_t asciiKey(unichar c,BOOL *shift) {
    *shift=NO;
    if(c>='a'&&c<='z') return 4+c-'a';
    if(c>='A'&&c<='Z') { *shift=YES; return 4+c-'A'; }
    if(c>='1'&&c<='9') return 0x1e + c - '1';
    if(c=='0') return 0x27;
    if(c=='\n'||c=='\r') return 0x28;
    if(c=='\t') return 0x2b;
    if(c==' ') return 0x2c;
    if(c==8||c==127) return 0x2a;
    NSString *plain=@"-=[]\\;'/`,.";
    const uint16_t codes[]={0x2d,0x2e,0x2f,0x30,0x31,0x33,0x34,0x38,0x35,0x36,0x37};
    NSString *shifted=@"_+{}|:\"?~<>";
    for(NSUInteger i=0;i<plain.length;i++) {
        if(c==[plain characterAtIndex:i]) return codes[i];
        if(c==[shifted characterAtIndex:i]) { *shift=YES; return codes[i]; }
    }
    NSString *digits=@"!@#$%^&*()";
    for(NSUInteger i=0;i<digits.length;++i) if(c==[digits characterAtIndex:i]) { *shift=YES; return i==9?0x27:(uint16_t)(0x1e + i); }
    return 0;
}
- (BOOL)supportsText:(NSString *)text {
    if(text.length>1024) return NO;
    // Validate the whole string before any side effects; unsupported Unicode is an error.
    for(NSUInteger i=0;i<text.length;++i) { BOOL shift; if(!asciiKey([text characterAtIndex:i],&shift)) return NO; }
    return YES;
}
- (BOOL)typeASCII:(NSString *)text {
    if(![self supportsText:text]) return NO;
    for(NSUInteger i=0;i<text.length;++i) {
        BOOL shift; uint16_t code=asciiKey([text characterAtIndex:i],&shift);
        if(shift&&![self key:0xe1 down:YES]) return NO;
        BOOL ok=[self key:code down:YES]&&[self key:code down:NO];
        if(shift) [self key:0xe1 down:NO];
        if(!ok) { [self releaseAll]; return NO; }
    } return YES;
}
- (BOOL)insertText:(NSString *)text {
    if(!IRBValidLiteralText(text)) return NO;
    if(!text.length) return YES;
    if(!self.literalTextReady) return NO;
    NSData *payload=[text dataUsingEncoding:NSUTF16LittleEndianStringEncoding allowLossyConversion:NO];
    if(!payload) return NO;
    // One literal Unicode event preserves surrogate pairs and grapheme clusters.
    // Encoding 1 is UTF-16LE. Do not reuse a touch sender, send Return, or fall
    // back to scancodes after dispatch: delivery is asynchronous and unverified.
    Event event=_unicode(kCFAllocatorDefault,mach_absolute_time(),payload.bytes,(uint32_t)payload.length,1,0);
    if(!event) return NO;
    _dispatch(_client,event); ++_textReports;
    CFRelease(event);
    return YES;
}
- (void)releaseAll {
    for(int i=0;i<10;++i) if(_down[i]) [self touch:i phase:2 x:_positions[i].x y:_positions[i].y];
    [self releaseKeys];
}
/* Singleton lives for SpringBoard's lifetime. Do not deallocate a registered
   HID observer while its run-loop callback still references it. */
@end
