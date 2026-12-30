#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <Security/Security.h>
#import <Security/SecProtocolOptions.h>
#import <CommonCrypto/CommonDigest.h>
#import <mach-o/dyld.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/stat.h>
#import <sys/utsname.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <signal.h>
#include <stdio.h>
#include <string.h>
#import "../common/IRBLocalPeer.h"
#import "../common/IRBValidation.h"

static NSData *privateFile(NSString *path,NSUInteger max) {
    int fd=open(path.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW);
    if(fd<0) return nil;
    struct stat st; BOOL ok=fstat(fd,&st)==0&&S_ISREG(st.st_mode)&&
        (st.st_uid==getuid()||st.st_uid==0)&&!(st.st_mode&0077)&&st.st_size>0&&(uint64_t)st.st_size<=max;
    NSMutableData *data=ok?[NSMutableData dataWithLength:(NSUInteger)st.st_size]:nil;
    size_t done=0;
    while(ok&&done<data.length) { ssize_t n=read(fd,(uint8_t *)data.mutableBytes+done,data.length-done); if(n<=0) { ok=NO; break; } done+=(size_t)n; }
    close(fd); return ok?data:nil;
}
static BOOL tokenEqual(NSString *a,NSString *b) {
    if(![a isKindOfClass:NSString.class]||![b isKindOfClass:NSString.class]) return NO;
    NSData *aa=[a dataUsingEncoding:NSUTF8StringEncoding],*bb=[b dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t ah[CC_SHA256_DIGEST_LENGTH],bh[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(aa.bytes,(CC_LONG)aa.length,ah); CC_SHA256(bb.bytes,(CC_LONG)bb.length,bh);
    volatile unsigned diff=0; for(int i=0;i<CC_SHA256_DIGEST_LENGTH;++i) diff|=ah[i]^bh[i];
    return diff==0;
}
static BOOL configIsValid(NSDictionary *config) {
    if(!config) return NO;
    NSString *token=config[@"token"],*pass=config[@"p12_password"];
    NSNumber *port=config[@"port"];
    if(![config[@"service"] isEqual:IRB_SERVICE]||
       ![token isKindOfClass:NSString.class]||token.length!=64||![pass isKindOfClass:NSString.class]||pass.length<32||
       !IRBFiniteNumber(port,1024,65535,YES)||port.intValue==7443) return NO;
    if(config[@"allow_loopback_tls"]&&!IRBIsJSONBoolean(config[@"allow_loopback_tls"])) return NO;
    if(config[@"loopback_only"]&&!IRBIsJSONBoolean(config[@"loopback_only"])) return NO;
    return YES;
}
static BOOL probeSymbolInFramework(const char *path,const char *symbol) {
    void *handle=dlopen(path,RTLD_LAZY|RTLD_NOLOAD);
    if(!handle) handle=dlopen(path,RTLD_LAZY|RTLD_LOCAL);
    return handle&&dlsym(handle,symbol)!=NULL;
}
static BOOL probeClassInFramework(const char *path,NSString *className) {
    if(NSClassFromString(className)) return YES;
    if(path) {
        void *handle=dlopen(path,RTLD_LAZY|RTLD_NOLOAD);
        if(!handle) handle=dlopen(path,RTLD_LAZY|RTLD_LOCAL);
        (void)handle;
    }
    return NSClassFromString(className)!=Nil;
}
static NSDictionary *probeSelfEntitlements(void) {
    NSMutableDictionary *result=[NSMutableDictionary dictionary];
    void *security=dlopen("/System/Library/Frameworks/Security.framework/Security",RTLD_LAZY|RTLD_NOLOAD);
    if(!security) security=dlopen("/System/Library/Frameworks/Security.framework/Security",RTLD_LAZY|RTLD_LOCAL);
    CFTypeRef (*taskCreate)(CFAllocatorRef)=security?dlsym(security,"SecTaskCreateFromSelf"):NULL;
    CFTypeRef (*copyEnt)(CFTypeRef,CFStringRef,CFErrorRef *)=security?dlsym(security,"SecTaskCopyValueForEntitlement"):NULL;
    if(!taskCreate||!copyEnt) return result;
    CFTypeRef task=taskCreate(NULL);
    if(!task) return result;
    NSArray<NSString *> *keys=@[
        @"platform-application",
        @"com.apple.private.security.container-required",
        @"com.apple.private.security.no-sandbox",
        @"com.apple.hid.manager.user-access-device"
    ];
    for(NSString *key in keys) {
        CFTypeRef value=copyEnt(task,(__bridge CFStringRef)key,NULL);
        if(value) {
            if(CFGetTypeID(value)==CFBooleanGetTypeID()) result[key]=IRBBool(CFEqual(value,kCFBooleanTrue));
            else result[key]=[NSString stringWithFormat:@"%@",(__bridge id)value];
            CFRelease(value);
        } else {
            result[key]=NSNull.null;
        }
    }
    CFRelease(task);
    return result;
}
static int runProbe(void) {
    struct utsname u; memset(&u,0,sizeof(u)); uname(&u);
    NSOperatingSystemVersion v=NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *iosVersion=[NSString stringWithFormat:@"%ld.%ld.%ld",(long)v.majorVersion,(long)v.minorVersion,(long)v.patchVersion];
    char exePath[PATH_MAX]={0}; uint32_t exeSize=sizeof(exePath);
    if(_NSGetExecutablePath(exePath,&exeSize)!=0) exePath[0]='\0';

    NSDictionary *bootstrap=IRBResolveJBRootInfo();
    NSString *stateDir=IRBStateDirectory();
    NSString *socketPath=IRBSocketPath();
    NSString *configPath=IRBStatePath(@"device-config.json");
    NSString *p12Path=IRBStatePath(@"server.p12");
    NSString *bridgeStatusPath=IRBStatePath(@"bridge-status.json");

    struct stat dirStat; BOOL dirExists=lstat(stateDir.fileSystemRepresentation,&dirStat)==0&&S_ISDIR(dirStat.st_mode);
    BOOL dirSecure=dirExists&&dirStat.st_uid==getuid()&&!(dirStat.st_mode&0077);
    struct stat sockStat; BOOL sockExists=lstat(socketPath.fileSystemRepresentation,&sockStat)==0&&S_ISSOCK(sockStat.st_mode);
    BOOL sockSecure=sockExists&&sockStat.st_uid==getuid()&&!(sockStat.st_mode&0077);

    NSDictionary *config=IRBDictionary(privateFile(configPath,IRB_MAX_CONTROL));
    BOOL validConfig=configIsValid(config);
    BOOL p12Present=privateFile(p12Path,65536)!=nil;
    BOOL allowLoopback=validConfig&&([config[@"allow_loopback_tls"] isEqual:@YES]||[config[@"loopback_only"] isEqual:@YES]);
    BOOL loopbackOnly=validConfig&&[config[@"loopback_only"] isEqual:@YES];

    NSDictionary *bridgeStatus=IRBDictionary(privateFile(bridgeStatusPath,IRB_MAX_CONTROL));
    NSMutableDictionary *bridgeProbe=[@{
        @"status_file_loaded":IRBBool(bridgeStatus!=nil),
        @"socket_exists":IRBBool(sockExists),
        @"socket_secure":IRBBool(sockSecure)
    } mutableCopy];
    if(bridgeStatus) {
        if([bridgeStatus[@"state"] isKindOfClass:NSString.class]) bridgeProbe[@"state"]=bridgeStatus[@"state"];
        if(IRBNumber(bridgeStatus[@"updated"])) {
            double age=[NSDate.date timeIntervalSince1970]-[bridgeStatus[@"updated"] doubleValue];
            bridgeProbe[@"status_age_seconds"]=@(age);
        }
        if(IRBNumber(bridgeStatus[@"pid"])) {
            pid_t sbPid=(pid_t)[bridgeStatus[@"pid"] intValue];
            BOOL alive=sbPid>0&&(kill(sbPid,0)==0||errno==EPERM);
            bridgeProbe[@"springboard_pid"]=@(sbPid);
            bridgeProbe[@"springboard_pid_alive"]=IRBBool(alive);
        }
        for(NSString *field in @[@"daemon_connected",@"locked",@"capabilities",@"capture_diagnostics",
                                 @"input_diagnostics",@"springboard_diagnostics",@"frontmostBundleID"]) {
            if(bridgeStatus[field]) bridgeProbe[field]=bridgeStatus[field];
        }
    }

    NSDictionary *localSymbols=@{
        @"quartzcore_CARenderServerRenderDisplay":IRBBool(probeSymbolInFramework("/System/Library/Frameworks/QuartzCore.framework/QuartzCore","CARenderServerRenderDisplay")),
        @"quartzcore_CADisplay":IRBBool(probeClassInFramework("/System/Library/Frameworks/QuartzCore.framework/QuartzCore",@"CADisplay")),
        @"iokit_IOHIDEventSystemClientCreate":IRBBool(probeSymbolInFramework("/System/Library/Frameworks/IOKit.framework/IOKit","IOHIDEventSystemClientCreate")),
        @"iokit_IOHIDEventSystemClientDispatchEvent":IRBBool(probeSymbolInFramework("/System/Library/Frameworks/IOKit.framework/IOKit","IOHIDEventSystemClientDispatchEvent")),
        @"iokit_IOHIDEventCreateDigitizerEvent":IRBBool(probeSymbolInFramework("/System/Library/Frameworks/IOKit.framework/IOKit","IOHIDEventCreateDigitizerEvent")),
        @"iokit_IOHIDEventCreateDigitizerFingerEvent":IRBBool(probeSymbolInFramework("/System/Library/Frameworks/IOKit.framework/IOKit","IOHIDEventCreateDigitizerFingerEvent")),
        @"iokit_IOHIDEventCreateUnicodeEvent":IRBBool(probeSymbolInFramework("/System/Library/Frameworks/IOKit.framework/IOKit","IOHIDEventCreateUnicodeEvent")),
        @"backboard_BKSHIDEventSetDigitizerInfo":IRBBool(probeSymbolInFramework("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices","BKSHIDEventSetDigitizerInfo")),
        @"coreservices_LSApplicationWorkspace":IRBBool(probeClassInFramework("/System/Library/Frameworks/CoreServices.framework/CoreServices",@"LSApplicationWorkspace")),
        @"frontboard_FBSSystemService":IRBBool(probeClassInFramework("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices",@"FBSSystemService"))
    };

    NSDictionary *report=@{
        @"service":IRB_SERVICE,
        @"mode":@"probe",
        @"verification_status":@"RUNTIME_PROBE_ONLY",
        @"os":@{
            @"machine":[NSString stringWithUTF8String:u.machine],
            @"darwin_release":[NSString stringWithUTF8String:u.release],
            @"ios_version":iosVersion,
            @"ios_build":IRBKernelOSVersion()
        },
        @"process":@{
            @"pid":@(getpid()),
            @"uid":@(getuid()),
            @"euid":@(geteuid()),
            @"gid":@(getgid()),
            @"is_mobile_uid":IRBBool(getuid()==501),
            @"is_root":IRBBool(getuid()==0||geteuid()==0),
            @"executable_path":[NSString stringWithUTF8String:exePath],
            @"entitlements":probeSelfEntitlements()
        },
        @"bootstrap":bootstrap,
        @"paths":@{
            @"state_dir":stateDir,
            @"state_dir_exists":IRBBool(dirExists),
            @"state_dir_secure":IRBBool(dirSecure),
            @"socket_path":socketPath,
            @"socket_exists":IRBBool(sockExists),
            @"config_path":configPath,
            @"config_present":IRBBool(access(configPath.fileSystemRepresentation,F_OK)==0),
            @"config_valid":IRBBool(validConfig),
            @"p12_present":IRBBool(p12Present),
            @"bridge_status_path":bridgeStatusPath,
            @"bridge_status_present":IRBBool(access(bridgeStatusPath.fileSystemRepresentation,F_OK)==0)
        },
        @"network":@{
            @"port":validConfig?config[@"port"]:@0,
            @"allow_loopback_tls":IRBBool(allowLoopback),
            @"loopback_only":IRBBool(loopbackOnly)
        },
        @"springboard_bridge":bridgeProbe,
        @"daemon_local_symbol_probe":localSymbols
    };
    NSError *jsonError=nil;
    NSData *output=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted|NSJSONWritingSortedKeys error:&jsonError];
    if(!output) {
        fprintf(stderr,"[IRB] Failed to encode probe JSON: %s\n",jsonError.localizedDescription.UTF8String);
        return 1;
    }
    fwrite(output.bytes,1,output.length,stdout);
    fputc('\n',stdout);
    return 0;
}
@interface IRBServer : NSObject
@property(nonatomic) BOOL cliAllowLoopback;
@property(nonatomic) BOOL cliLoopbackOnly;
- (BOOL)start;
@end
@implementation IRBServer {
    NSDictionary *_config;
    nw_listener_t _listener;
    nw_connection_t _connection;
    IRBLocalPeer *_bridge;
    NSMutableData *_received;
    uint32_t _rx,_tx;
    uint64_t _generation,_cooldown,_connectedAt,_lastActivity,_rateStart;
    NSUInteger _pendingBytes,_commands;
    BOOL _authenticated,_authorized,_allowLoopback,_loopbackOnly;
    int _localSocket;
}
- (BOOL)start {
    _config=IRBDictionary(privateFile(IRBStatePath(@"device-config.json"),IRB_MAX_CONTROL));
    if(!configIsValid(_config)) {
        NSLog(@"[IRB] Missing/invalid OpenCode pairing in %@ (requires mode 0600 and a dedicated port).",IRBStateDirectory()); return NO;
    }
    NSString *pass=_config[@"p12_password"];
    NSNumber *port=_config[@"port"];
    _loopbackOnly=_cliLoopbackOnly||[_config[@"loopback_only"] isEqual:@YES];
    _allowLoopback=_loopbackOnly||_cliAllowLoopback||[_config[@"allow_loopback_tls"] isEqual:@YES];
    NSData *p12=privateFile(IRBStatePath(@"server.p12"),65536); CFArrayRef items=NULL;
    OSStatus status=p12?SecPKCS12Import((__bridge CFDataRef)p12,
           (__bridge CFDictionaryRef)@{(id)kSecImportExportPassphrase:pass},&items):errSecParam;
    if(status||!items||CFArrayGetCount(items)==0) { if(items) CFRelease(items); NSLog(@"[IRB] PKCS12 identity could not be loaded (%d).",(int)status); return NO; }
    NSDictionary *first=(__bridge NSDictionary *)CFArrayGetValueAtIndex(items,0);
    SecIdentityRef identity=(__bridge SecIdentityRef)first[(id)kSecImportItemIdentity];
    sec_identity_t localIdentity=identity?sec_identity_create(identity):nil;
    CFRelease(items);
    if(!localIdentity) return NO;
    nw_parameters_t params=nw_parameters_create_secure_tcp(^(nw_protocol_options_t tls) {
        sec_protocol_options_t options=nw_tls_copy_sec_protocol_options(tls);
        sec_protocol_options_set_min_tls_protocol_version(options,tls_protocol_version_TLSv12);
        sec_protocol_options_set_local_identity(options,localIdentity);
    },^(nw_protocol_options_t tcp) { nw_tcp_options_set_no_delay(tcp,true); });
    NSString *portText=port.stringValue;
    NSString *bindMode=@"Wi-Fi";
    if(_loopbackOnly) {
        // Explicit local-only TLS mode for co-located personal-agent-ios.
        nw_parameters_set_required_interface_type(params,nw_interface_type_loopback);
        nw_parameters_set_local_endpoint(params,nw_endpoint_create_host("127.0.0.1",portText.UTF8String));
        bindMode=@"loopback-only TLS (127.0.0.1)";
    } else if(_allowLoopback) {
        // Explicit Wi-Fi + loopback TLS mode: prohibit cellular/wired/other; TLS + IRB_AUTH still mandatory.
        nw_parameters_prohibit_interface_type(params,nw_interface_type_cellular);
        nw_parameters_prohibit_interface_type(params,nw_interface_type_wired);
        nw_parameters_prohibit_interface_type(params,nw_interface_type_other);
        nw_parameters_set_local_endpoint(params,nw_endpoint_create_host("0.0.0.0",portText.UTF8String));
        bindMode=@"Wi-Fi + loopback TLS (127.0.0.1)";
    } else {
        // Default policy: Wi-Fi only. No UPnP/NAT traversal or public exposure setup.
        nw_parameters_set_required_interface_type(params,nw_interface_type_wifi);
        nw_parameters_set_local_endpoint(params,nw_endpoint_create_host("0.0.0.0",portText.UTF8String));
    }
    _listener=nw_listener_create(params);
    if(!_listener) return NO;
    nw_listener_set_queue(_listener,dispatch_get_main_queue());
    __weak IRBServer *weak=self;
    nw_listener_set_state_changed_handler(_listener,^(nw_listener_state_t state,nw_error_t error) {
        if(state==nw_listener_state_failed) { NSLog(@"[IRB] Listener failed: %d",nw_error_get_error_code(error)); exit(1); }
        if(state==nw_listener_state_ready) NSLog(@"[IRB] TLS listener ready (%@ on port %@); paired clients require TLS pin + IRB_AUTH while unlocked.",bindMode,portText);
    });
    nw_listener_set_new_connection_handler(_listener,^(nw_connection_t c) { [weak acceptNetwork:c]; });
    if(![self startLocal]) return NO;
    nw_listener_start(_listener);
    [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        (void)timer; uint64_t now=IRBNow();
        if(self->_connection&&((!self->_authenticated&&now-self->_connectedAt>10000000)||
           (self->_authenticated&&!self->_authorized&&now-self->_connectedAt>55000000)||
           (self->_authorized&&now-self->_lastActivity>15000000))) [self disconnect:@"connection timed out"];
    }];
    return YES;
}
- (BOOL)connectionInterfaceAllowed:(nw_connection_t)c {
    nw_path_t path=nw_connection_copy_current_path(c);
    if(!path) return !_allowLoopback;
    if(nw_path_uses_interface_type(path,nw_interface_type_cellular)||
       nw_path_uses_interface_type(path,nw_interface_type_wired)||
       nw_path_uses_interface_type(path,nw_interface_type_other)) return NO;
    if(_loopbackOnly) {
        if(nw_path_uses_interface_type(path,nw_interface_type_loopback)) return YES;
        nw_endpoint_t ep=nw_connection_copy_endpoint(c);
        const char *host=ep?nw_endpoint_get_hostname(ep):NULL;
        return host&&(strcmp(host,"127.0.0.1")==0||strcmp(host,"::1")==0);
    }
    return YES;
}
- (BOOL)startLocal {
    NSString *stateDir=IRBStateDirectory();
    NSString *socketPath=IRBSocketPath();
    struct stat st;
    if(lstat(stateDir.fileSystemRepresentation,&st)||!S_ISDIR(st.st_mode)||st.st_uid!=getuid()||(st.st_mode&0077)) {
        NSLog(@"[IRB] Private state directory %@ must be owned by mobile with mode 0700.",stateDir); return NO;
    }
    _localSocket=socket(AF_UNIX,SOCK_STREAM,0);
    if(_localSocket<0) return NO;
    unlink(socketPath.fileSystemRepresentation);
    struct sockaddr_un addr={0}; addr.sun_family=AF_UNIX;
    if(strlen(socketPath.fileSystemRepresentation)>=sizeof(addr.sun_path)) {
        NSLog(@"[IRB] Socket path exceeds UNIX sun_path limit: %@",socketPath);
        close(_localSocket); _localSocket=-1; return NO;
    }
    strlcpy(addr.sun_path,socketPath.fileSystemRepresentation,sizeof(addr.sun_path));
    mode_t previous=umask(0077);
    int result=bind(_localSocket,(struct sockaddr *)&addr,sizeof(addr)); umask(previous);
    if(result||listen(_localSocket,2)) return NO;
    chmod(socketPath.fileSystemRepresentation,0600);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
        while(YES) {
            int fd=accept(self->_localSocket,NULL,NULL); if(fd<0) continue;
            uid_t uid; gid_t gid;
            if(getpeereid(fd,&uid,&gid)||uid!=getuid()) { close(fd); continue; }
            dispatch_sync(dispatch_get_main_queue(),^{
                if(self->_bridge) { close(fd); return; }
                self->_bridge=[[IRBLocalPeer alloc] initWithSocket:fd]; __weak IRBServer *weak=self;
                self->_bridge.received=^(irb_header h,NSData *data) { [weak fromBridge:h data:data]; };
                self->_bridge.disconnected=^{ IRBServer *s=weak; if(!s) return; s->_bridge=nil; [s disconnect:@"SpringBoard bridge disconnected"]; };
                [self->_bridge start];
            });
        }
    }); return YES;
}
- (void)acceptNetwork:(nw_connection_t)c {
    if(_connection||IRBNow()<_cooldown||!_bridge) { nw_connection_cancel(c); return; }
    _connection=c; ++_generation; _rx=0; _tx=0; _pendingBytes=0;
    _authenticated=NO; _authorized=NO;
    _received=[NSMutableData data]; _connectedAt=IRBNow(); _lastActivity=_connectedAt;
    _commands=0; _rateStart=_connectedAt;
    uint64_t generation=_generation; __weak IRBServer *weak=self;
    nw_connection_set_queue(c,dispatch_get_main_queue());
    nw_connection_set_state_changed_handler(c,^(nw_connection_state_t state,nw_error_t error) {
        (void)error; IRBServer *s=weak; if(!s||s->_generation!=generation) return;
        if(state==nw_connection_state_ready) {
            if(![s connectionInterfaceAllowed:c]) { [s disconnect:@"disallowed network interface"]; return; }
            [s receive:generation];
        } else if(state==nw_connection_state_failed||state==nw_connection_state_cancelled) [s disconnect:@"TLS connection ended"];
    }); nw_connection_start(c);
}
- (void)disconnect:(NSString *)reason {
    if(!_connection) return;
    // Tag all local session messages. Late JPEG replies cannot cross into a new session.
    if(_authenticated) [_bridge send:IRB_STOP flags:0 pts:_generation data:nil];
    nw_connection_t c=_connection; _connection=nil; ++_generation;
    _authenticated=NO; _authorized=NO; _received=nil; _pendingBytes=0;
    _cooldown=MAX(_cooldown,IRBNow()+2000000);
    nw_connection_cancel(c); NSLog(@"[IRB] %@",reason);
}
- (void)send:(uint8_t)type flags:(uint8_t)flags pts:(uint64_t)pts data:(NSData *)data {
    if(!_connection) return;
    if(data.length>IRB_MAX_PAYLOAD||_pendingBytes+data.length>IRB_MAX_PAYLOAD+IRB_MAX_RESPONSE) { [self disconnect:@"outbound queue limit"]; return; }
    NSData *packet=IRBPacket(type,flags,++_tx,pts,data); _pendingBytes+=packet.length;
    uint64_t generation=_generation;
    dispatch_data_t bytes=dispatch_data_create(packet.bytes,packet.length,dispatch_get_main_queue(),^{ (void)packet; });
    nw_connection_send(_connection,bytes,NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT,false,^(nw_error_t error) {
        if(generation!=self->_generation) return;
        self->_pendingBytes-=packet.length;
        if(error) [self disconnect:@"TLS write failed"];
    });
}
- (void)receive:(uint64_t)generation {
    if(!_connection||generation!=_generation) return;
    nw_connection_receive(_connection,1,65536,^(dispatch_data_t content,nw_content_context_t context,bool complete,nw_error_t error) {
        (void)context;
        if(generation!=self->_generation) return;
        if(content) dispatch_data_apply(content,^bool(dispatch_data_t region,size_t offset,const void *p,size_t n) {
            (void)region; (void)offset; [self->_received appendBytes:p length:n]; return true;
        });
        [self parse];
        if(generation!=self->_generation) return;
        if(error||complete) [self disconnect:@"peer closed TLS stream"]; else [self receive:generation];
    });
}
- (void)parse {
    while(_received.length>=IRB_HEADER_SIZE&&_connection) {
        irb_header h;
        if(!irb_unpack(_received.bytes,_received.length,&h)||
           (!_authenticated&&h.type!=IRB_AUTH)||(_authenticated&&h.type!=IRB_CONTROL&&h.type!=IRB_PING)) {
            [self disconnect:@"invalid client frame"]; return;
        }
        if(_received.length<IRB_HEADER_SIZE+h.length) return;
        if(h.sequence!=++_rx) { [self disconnect:@"invalid frame sequence"]; return; }
        NSData *data=[_received subdataWithRange:NSMakeRange(IRB_HEADER_SIZE,h.length)];
        [_received replaceBytesInRange:NSMakeRange(0,IRB_HEADER_SIZE+h.length) withBytes:NULL length:0];
        uint64_t now=IRBNow(); _lastActivity=now;
        if(now-_rateStart>1000000) { _rateStart=now; _commands=0; }
        if(++_commands>300) { [self disconnect:@"command rate limit"]; return; }
        if(!_authenticated) {
            NSDictionary *auth=IRBDictionary(data);
            if(!tokenEqual(auth[@"token"],_config[@"token"])) { _cooldown=now+3000000; [self disconnect:@"authentication failed"]; return; }
            _authenticated=YES;
            [self send:IRB_RESPONSE flags:0 pts:0 data:IRBJSON(@{@"event":@"authenticated"})];
            BOOL control=[auth[@"control"] isEqual:@YES];
            [_bridge send:IRB_START flags:0 pts:_generation data:IRBJSON(@{@"control":IRBBool(control)})];
        } else if(h.type==IRB_PING) [self send:IRB_PONG flags:0 pts:h.pts_us data:data];
        else {
            NSDictionary *r=IRBDictionary(data);
            if(!_authorized||!IRBFiniteNumber(r[@"id"],1,2147483647,YES)) {
                [self disconnect:@"invalid or unapproved command"]; return;
            }
            if(!IRBValidateMobileUseRequest(r)) {
                [self send:IRB_RESPONSE flags:0 pts:0 data:IRBJSON(IRBReply(r,nil,@"unsupported operation or invalid arguments"))];
                continue;
            }
            if([r[@"op"] isEqual:@"disconnect"]) { [self disconnect:@"remote disconnected"]; return; }
            [_bridge send:IRB_CONTROL flags:0 pts:_generation data:data];
        }
    }
}
- (void)fromBridge:(irb_header)h data:(NSData *)data {
    if(!_authenticated||h.pts_us!=_generation) return;
    if(h.type==IRB_STOP) {
        NSDictionary *stop=IRBDictionary(data); NSString *reason=[stop[@"reason"] isKindOfClass:NSString.class]?stop[@"reason"]:@"session stopped on iPhone";
        [self disconnect:reason]; return;
    }
    if(h.type==IRB_RESPONSE) {
        if(!_authorized) {
            if(h.flags) { [self disconnect:@"invalid authorization response"]; return; }
            NSDictionary *r=IRBDictionary(data);
            if([r[@"event"] isEqual:@"authorized"]) _authorized=YES;
        }
        [self send:IRB_RESPONSE flags:h.flags pts:0 data:data];
    }
}
@end
int main(int argc,const char *argv[]) {
    @autoreleasepool {
        signal(SIGPIPE,SIG_IGN);
        BOOL probeMode=NO,allowLoopback=NO,loopbackOnly=NO;
        for(int i=1;i<argc;++i) {
            if(strcmp(argv[i],"--probe")==0) probeMode=YES;
            else if(strcmp(argv[i],"--bind-loopback")==0) allowLoopback=YES;
            else if(strcmp(argv[i],"--loopback-only")==0) { allowLoopback=YES; loopbackOnly=YES; }
            else if(strcmp(argv[i],"--help")==0||strcmp(argv[i],"-h")==0) {
                printf("Usage: iosremotebridge-opencoded [--probe] [--bind-loopback] [--loopback-only]\n");
                return 0;
            } else {
                fprintf(stderr,"Unknown option: %s\n",argv[i]);
                return 64;
            }
        }
        if(probeMode) return runProbe();
        IRBServer *server=[IRBServer new];
        server.cliAllowLoopback=allowLoopback;
        server.cliLoopbackOnly=loopbackOnly;
        if(![server start]) return 78;
        [NSRunLoop.mainRunLoop run];
    } return 0;
}

