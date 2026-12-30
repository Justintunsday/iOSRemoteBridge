#import "../ios/common/IRBValidation.h"
#import "../ios/common/IRBFramePixels.h"
#include <stdio.h>
#include <stdlib.h>
static void require(BOOL value) { if(!value) { fprintf(stderr,"command validation failed\n"); exit(1); } }
int main(void) { @autoreleasepool {
    require(IRBValidateRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3},NO));
    require(IRBValidateRequest(@{@"op":@"control_center",@"id":@1},NO));
    require(IRBValidateRequest(@{@"op":@"insert_text",@"id":@1,@"text":@"AI 直接输入\n你好 😀 👩🏽‍💻 café"},NO));
    require(IRBValidateRequest(@{@"op":@"insert_text",@"id":@1,@"text":@""},NO));
    NSString *boundary=[@"😀" stringByPaddingToLength:1024 withString:@"😀" startingAtIndex:0];
    require(IRBValidateRequest(@{@"op":@"insert_text",@"id":@1,@"text":boundary},NO));
    require(!IRBValidateRequest(@{@"op":@"insert_text",@"id":@1,@"text":[boundary stringByAppendingString:@"x"]},NO));
    unichar unpaired[]={0xd800};
    require(!IRBValidLiteralText([NSString stringWithCharacters:unpaired length:1]));
    unpaired[0]=0xdc00;
    require(!IRBValidLiteralText([NSString stringWithCharacters:unpaired length:1]));
    require(IRBValidateRequest(@{@"op":@"keyboard_mode",@"id":@1,@"enabled":@YES},NO));
    require(IRBValidateRequest(@{@"op":@"key_event",@"id":@1,@"usage":@225,@"down":@NO},NO));
    require(IRBValidateRequest(@{@"op":@"mouse_event",@"id":@1,@"x":@0,@"y":@1,@"buttons":@31,@"wheel":@-127},NO));
    require(IRBValidateRequest(@{@"op":@"mouse_delta",@"id":@1,@"dx":@-32767,@"dy":@32767,@"buttons":@31,@"wheel":@-127},NO));
    require(IRBValidateRequest(@{@"op":@"configure",@"id":@0,@"bitrate":@1000000},YES));
    require(!IRBValidateRequest(@{@"op":@"configure",@"id":@0,@"bitrate":@1000000},NO));
    require(IRBValidateMobileUseRequest(@{@"op":@"get_screen_frame",@"id":@1}));
    require(IRBValidateMobileUseRequest(@{@"op":@"insert_text",@"id":@1,@"text":@"你好 😀"}));
    NSString *observation=@"00000000abcdef01";
    require(IRBValidateMobileUseRequest(@{@"op":@"get_screen_frame",@"id":@1,@"jpeg_binary":@YES}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"get_screen_frame",@"id":@1,@"jpeg_binary":@1}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,@"jpeg_binary":@YES}));
    require(IRBValidateMobileUseRequest(@{@"op":@"get_screen_frame",@"id":@1,@"known_observation":observation}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,@"known_observation":observation}));
    require(IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,@"observation":observation}));
    require(IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,
        @"observation":observation,@"wait_for_observation_ms":@2000}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,@"wait_for_observation_ms":@2000}));
    for(id invalidWait in @[@YES,@0,@2001,@1.5]) {
        require(!IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,
            @"observation":observation,@"wait_for_observation_ms":invalidWait}));
    }
    require(IRBValidateMobileUseRequest(@{@"op":@"swipe",@"id":@1,@"x":@.5,@"y":@.8,
        @"to_x":@.5,@"to_y":@.2,@"duration_ms":@400,@"observation":observation}));
    require(IRBValidateMobileUseRequest(@{@"op":@"insert_text",@"id":@1,@"text":@"ok",@"observation":observation}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"get_screen_frame",@"id":@1,@"observation":observation}));
    for(id invalid in @[NSNull.null,@123,@"00000000ABCDEF01",@"00000000abcdef01\n",@"0"]) {
        require(!IRBValidateMobileUseRequest(@{@"op":@"tap",@"id":@1,@"x":@.5,@"y":@.3,@"observation":invalid}));
        require(!IRBValidateMobileUseRequest(@{@"op":@"get_screen_frame",@"id":@1,@"known_observation":invalid}));
    }
    require(!IRBValidateMobileUseRequest(@{@"op":@"configure",@"id":@1,@"bitrate":@1000000}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"keyboard_mode",@"id":@1,@"enabled":@YES}));
    require(!IRBValidateMobileUseRequest(@{@"op":@"touch",@"id":@1,@"x":@.5,@"y":@.5,@"finger":@0,@"phase":@0}));
    NSArray *bad=@[
        @{@"op":@"tap",@"id":@1,@"x":NSNull.null,@"y":@.3},
        @{@"op":@"tap",@"id":@1,@"x":@[],@"y":@.3},
        @{@"op":@"tap",@"id":@1,@"x":@".5",@"y":@.3},
        @{@"op":@"tap",@"id":@1,@"x":@(NAN),@"y":@.3},
        @{@"op":@"touch",@"id":@1,@"x":@.5,@"y":@.3,@"finger":@.1,@"phase":@0},
        @{@"op":@"touch",@"id":@1,@"x":@.5,@"y":@.3,@"finger":@10,@"phase":@0},
        @{@"op":@"type_text",@"id":@1,@"text":@{}},
        @{@"op":@"insert_text",@"id":@1,@"text":@{}},
        @{@"op":@"insert_text",@"id":@1},
        @{@"op":@"insert_text",@"id":@1,@"text":@"ok",@"usage":@40},
        @{@"op":@"get_device_info",@"id":@YES},
        @{@"op":@"get_device_info",@"id":@1,@"extra":@"unknown"},
        @{@"op":@"configure",@"id":@1,@"bitrate":@1000000,@"fps":@60},
        @{@"op":@"configure",@"id":@1,@"bitrate":@1000000,@"fps":@45,@"scale":@.5},
        @{@"op":@"launch_app",@"id":@1,@"bundle_id":NSNull.null},
        @{@"op":@"key",@"id":@1,@"usage":@65540},
        @{@"op":@"key",@"id":@1,@"usage":@40,@"down":@YES},
        @{@"op":@"keyboard_mode",@"id":@1,@"enabled":@1},
        @{@"op":@"key_event",@"id":@1,@"usage":@225,@"down":@"false"},
        @{@"op":@"key_event",@"id":@1,@"usage":@232,@"down":@YES},
        @{@"op":@"mouse_event",@"id":@1,@"x":@.5,@"y":@.5,@"buttons":@32,@"wheel":@0},
        @{@"op":@"mouse_event",@"id":@1,@"x":@.5,@"y":@.5,@"buttons":@YES,@"wheel":@0},
        @{@"op":@"mouse_event",@"id":@1,@"x":@.5,@"y":@.5,@"buttons":@0,@"wheel":@128},
        @{@"op":@"mouse_event",@"id":@1,@"x":@.5,@"y":@.5,@"buttons":@0,@"wheel":@.5},
        @{@"op":@"mouse_event",@"id":@1,@"x":@.5,@"y":@.5,@"buttons":@0},
        @{@"op":@"mouse_delta",@"id":@1,@"dx":@32768,@"dy":@0,@"buttons":@0,@"wheel":@0},
        @{@"op":@"mouse_delta",@"id":@1,@"dx":@YES,@"dy":@0,@"buttons":@0,@"wheel":@0},
        @{@"op":@"mouse_delta",@"id":@1,@"dx":@.5,@"dy":@0,@"buttons":@0,@"wheel":@0},
        @{@"op":@"mouse_delta",@"id":@1,@"dx":@0,@"dy":NSNull.null,@"buttons":@0,@"wheel":@0},
        @{@"op":@"unknown",@"id":@1}
    ];
    for(NSDictionary *r in bad) require(!IRBValidateRequest(r,NO));
    require(IRBDictionary(nil)==nil);
    uint8_t frame[]={1,2,3,4,90,91,5,6,7,8,92,93}, saved[8];
    require(!IRBCompareAndSavePixels(frame,6,saved,4,2,false));
    require(IRBCompareAndSavePixels(frame,6,saved,4,2,true));
    frame[4]=0; frame[11]=0;
    require(IRBCompareAndSavePixels(frame,6,saved,4,2,true));
    frame[9]=0;
    require(!IRBEqualPixels(frame,6,saved,4,2));
    frame[9]=8;
    require(IRBEqualPixels(frame,6,saved,4,2));
    frame[9]=0;
    require(!IRBCompareAndSavePixels(frame,6,saved,4,2,true));
    require(IRBCompareAndSavePixels(frame,6,saved,4,2,true));
    frame[0]=0;
    require(!IRBCompareAndSavePixels(frame,6,saved,4,2,true));
    require(IRBDictionary([@"[]" dataUsingEncoding:NSUTF8StringEncoding])==nil);
    for(NSString *error in @[@"",@"simulated rejection"]) {
        NSDictionary *reply=IRBDictionary(IRBJSON(IRBReply(@{@"id":@42},@{@"state":@"submitted"},error.length?error:nil)));
        require(CFGetTypeID((__bridge CFTypeRef)reply[@"ok"])==CFBooleanGetTypeID());
        require([reply[@"ok"] boolValue]==(error.length==0));
        require([reply[@"id"] isEqual:@42]);
        require(error.length?reply[@"error"]!=nil:reply[@"result"]!=nil);
    }
    require(IRBIsJSONBoolean(@YES)&&IRBIsJSONBoolean(@NO));
    require(!IRBIsJSONBoolean(@1)&&!IRBIsJSONBoolean(@0)&&!IRBIsJSONBoolean(@"true"));
    NSDictionary *jbInfo=IRBResolveJBRootInfo();
    require([jbInfo[@"compiled_scheme"] isKindOfClass:NSString.class]);
    require([jbInfo[@"scheme"] isKindOfClass:NSString.class]);
    require([IRBStateDirectory() hasSuffix:@"/iOSRemoteBridgeOpenCode"]);
    require([IRBSocketPath() hasSuffix:@"/bridge.sock"]);
    require([IRBKernelOSVersion() isKindOfClass:NSString.class]);
    puts("Foundation schema checks and real JSON boolean reply serialization passed");
} return 0; }

