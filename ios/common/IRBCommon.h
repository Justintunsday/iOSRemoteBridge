#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import "../../shared/irb_protocol.h"
#include <dirent.h>
#include <dlfcn.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
extern const char *jbroot(const char *path) __attribute__((weak_import));
#endif

#define IRB_SERVICE @"opencode-mobile-use"
#define IRB_PRIMARY_STATE_DIRECTORY @"/var/mobile/Library/iOSRemoteBridgeOpenCode"

static inline NSString *IRBCompiledScheme(void) {
#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    return @"roothide";
#elif defined(THEOS_PACKAGE_SCHEME_ROOTLESS)
    return @"rootless";
#else
    return @"rootful";
#endif
}

static inline NSString *IRBTrimTrailingSlash(NSString *path) {
    if (!path.length) return @"";
    while (path.length > 1 && [path hasSuffix:@"/"]) {
        path = [path substringToIndex:path.length - 1];
    }
    return path;
}

static inline BOOL IRBIsRootHidePath(NSString *path) {
    return path.length > 0 && [path containsString:@".jbroot-"];
}

static inline NSString *IRBResolveDotJBRootNearAddress(const void *symbolAddress) {
    Dl_info info;
    if (!symbolAddress || !dladdr(symbolAddress, &info) || !info.dli_fname) return nil;
    const char *slash = strrchr(info.dli_fname, '/');
    if (!slash || slash == info.dli_fname) return nil;
    size_t dirLen = (size_t)(slash - info.dli_fname);
    if (dirLen + sizeof("/.jbroot") >= PATH_MAX) return nil;
    char linkPath[PATH_MAX];
    memcpy(linkPath, info.dli_fname, dirLen);
    memcpy(linkPath + dirLen, "/.jbroot", sizeof("/.jbroot"));
    char resolved[PATH_MAX];
    if (!realpath(linkPath, resolved)) return nil;
    NSString *candidate = IRBTrimTrailingSlash([NSString stringWithUTF8String:resolved]);
    return (candidate.length > 1) ? candidate : nil;
}

static inline NSString *IRBScanRootHideContainer(void) {
    static const char *const kAppsDir = "/var/containers/Bundle/Application";
    DIR *dir = opendir(kAppsDir);
    if (!dir) return nil;
    NSString *found = nil;
    struct dirent *entry = NULL;
    while ((entry = readdir(dir)) != NULL) {
        if (strncmp(entry->d_name, ".jbroot-", 8) != 0) continue;
        const char *hex = entry->d_name + 8;
        if (!hex[0]) continue;
        BOOL allHex = YES;
        for (const char *p = hex; *p; ++p) {
            if (!((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'f') || (*p >= 'A' && *p <= 'F'))) {
                allHex = NO;
                break;
            }
        }
        if (allHex) {
            found = [NSString stringWithFormat:@"%s/%s", kAppsDir, entry->d_name];
            break;
        }
    }
    closedir(dir);
    return found;
}

static inline NSDictionary *IRBResolveJBRootInfo(void) {
    typedef const char *(*IRBJBRootFn)(const char *);
    typedef const char *(*IRBLibrootPrefixFn)(void);
    NSString *root = nil;
    NSString *scheme = @"none";
    NSString *source = @"none";

#if defined(THEOS_PACKAGE_SCHEME_ROOTHIDE)
    if (jbroot != NULL) {
        const char *raw = jbroot("/");
        if (raw && raw[0]) {
            NSString *candidate = IRBTrimTrailingSlash([NSString stringWithUTF8String:raw]);
            if (candidate.length > 1) {
                root = candidate;
                scheme = IRBIsRootHidePath(candidate) ? @"roothide" : @"custom";
                source = @"libroothide";
            }
        }
    }
#endif

    if (!root) {
        IRBJBRootFn dynJBRoot = (IRBJBRootFn)dlsym(RTLD_DEFAULT, "jbroot");
        if (dynJBRoot) {
            const char *raw = dynJBRoot("/");
            if (raw && raw[0]) {
                NSString *candidate = IRBTrimTrailingSlash([NSString stringWithUTF8String:raw]);
                if (candidate.length > 1) {
                    root = candidate;
                    scheme = IRBIsRootHidePath(candidate) ? @"roothide" : @"custom";
                    source = @"dlsym_jbroot";
                }
            }
        }
    }

    if (!root) {
        IRBLibrootPrefixFn prefixFn = (IRBLibrootPrefixFn)dlsym(RTLD_DEFAULT, "libroot_get_jbroot_prefix");
        if (!prefixFn) prefixFn = (IRBLibrootPrefixFn)dlsym(RTLD_DEFAULT, "libroot_dyn_get_jbroot_prefix");
        if (!prefixFn) {
            const char *libCandidates[] = {
                "@loader_path/.jbroot/usr/lib/libroot.dylib",
                "libroot.dylib"
            };
            for (size_t i = 0; i < sizeof(libCandidates) / sizeof(libCandidates[0]) && !prefixFn; ++i) {
                void *handle = dlopen(libCandidates[i], RTLD_LAZY | RTLD_LOCAL);
                if (handle) {
                    prefixFn = (IRBLibrootPrefixFn)dlsym(handle, "libroot_get_jbroot_prefix");
                    if (!prefixFn) prefixFn = (IRBLibrootPrefixFn)dlsym(handle, "libroot_dyn_get_jbroot_prefix");
                }
            }
        }
        if (prefixFn) {
            const char *raw = prefixFn();
            if (raw && raw[0]) {
                NSString *candidate = IRBTrimTrailingSlash([NSString stringWithUTF8String:raw]);
                if (candidate.length > 1) {
                    root = candidate;
                    scheme = IRBIsRootHidePath(candidate) ? @"roothide"
                           : [candidate isEqualToString:@"/var/jb"] ? @"rootless" : @"custom";
                    source = @"libroot";
                }
            }
        }
    }

    if (!root) {
        NSString *candidate = IRBResolveDotJBRootNearAddress((const void *)&IRBResolveJBRootInfo);
        if (candidate) {
            root = candidate;
            scheme = IRBIsRootHidePath(candidate) ? @"roothide"
                   : [candidate isEqualToString:@"/var/jb"] ? @"rootless" : @"custom";
            source = @".jbroot_symlink";
        }
    }

    if (!root) {
        NSString *scanned = IRBScanRootHideContainer();
        if (scanned) {
            root = scanned;
            scheme = @"roothide";
            source = @"jbroot_scan";
        }
    }

    if (!root && access("/var/jb", F_OK) == 0) {
        root = @"/var/jb";
        scheme = @"rootless";
        source = @"var_jb_fallback";
    }

    return @{
        @"jbroot": root ?: @"",
        @"scheme": scheme,
        @"source": source,
        @"compiled_scheme": IRBCompiledScheme(),
    };
}

static inline NSString *IRBStateDirectory(void) {
    NSString *primary = IRB_PRIMARY_STATE_DIRECTORY;
    NSString *primaryConfig = [primary stringByAppendingPathComponent:@"device-config.json"];
    if (access(primaryConfig.fileSystemRepresentation, F_OK) == 0) return primary;
    NSDictionary *info = IRBResolveJBRootInfo();
    NSString *root = info[@"jbroot"];
    if ([info[@"scheme"] isEqualToString:@"rootless"] && root.length > 1) {
        NSString *legacy = [root stringByAppendingPathComponent:@"var/mobile/Library/iOSRemoteBridgeOpenCode"];
        NSString *legacyConfig = [legacy stringByAppendingPathComponent:@"device-config.json"];
        if (access(legacyConfig.fileSystemRepresentation, F_OK) == 0) return legacy;
    }
    return primary;
}

static inline NSString *IRBStatePath(NSString *component) {
    return [IRBStateDirectory() stringByAppendingPathComponent:component];
}

static inline NSString *IRBSocketPath(void) {
    return IRBStatePath(@"bridge.sock");
}

static inline NSString *IRBKernelOSVersion(void) {
    char buf[64] = {0};
    size_t len = sizeof(buf) - 1;
    if (sysctlbyname("kern.osversion", buf, &len, NULL, 0) == 0 && buf[0]) {
        return [NSString stringWithUTF8String:buf];
    }
    return @"";
}

static inline BOOL IRBIsJSONBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static inline uint64_t IRBNow(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000;
}
static inline NSData *IRBJSON(id object) {
    return [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
}
static inline NSDictionary *IRBDictionary(NSData *data) {
    if(!data) return nil;
    id obj=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [obj isKindOfClass:NSDictionary.class]?obj:nil;
}
static inline NSNumber *IRBBool(BOOL value) {
    // Boxing a C comparison or !expression can produce JSON 0/1 instead of
    // true/false. Use explicit Foundation boolean objects on the wire.
    return value?@YES:@NO;
}
static inline NSDictionary *IRBReply(NSDictionary *request,id result,NSString *error) {
    NSMutableDictionary *reply=[@{@"id":request[@"id"]?:@0,@"ok":IRBBool(error==nil)} mutableCopy];
    if([request[@"op"] isKindOfClass:NSString.class]) reply[@"op"]=request[@"op"];
    if(error) reply[@"error"]=error; else reply[@"result"]=result?:@{};
    return reply;
}
static inline NSNumber *IRBNumber(id value) {
    return [value isKindOfClass:NSNumber.class]?value:nil;
}
static inline double IRBReal(id value) {
    return IRBNumber(value)?[value doubleValue]:NAN;
}
static inline NSData *IRBPacket(uint8_t type, uint8_t flags, uint32_t sequence,
                               uint64_t pts, NSData *data) {
    uint8_t h[IRB_HEADER_SIZE];
    irb_header header={type,flags,(uint32_t)data.length,sequence,pts}; irb_pack(h,header);
    NSMutableData *out=[NSMutableData dataWithBytes:h length:sizeof(h)];
    if(data) [out appendData:data];
    return out;
}
