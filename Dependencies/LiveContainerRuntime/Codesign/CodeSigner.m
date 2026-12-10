//
//  CodeSigner.m
//  codesign
//
//  Created by samsam on 1/15/26.
//

#import "CodeSigner.h"
#import <Security/Security.h>
// 上游工程由 Security 私有头提供 SPI_AVAILABLE；这里兜底，避免 SDK 版本差异导致编译失败。
#ifndef SPI_AVAILABLE
#define SPI_AVAILABLE(...) API_AVAILABLE(__VA_ARGS__)
#endif
#import "SecCodeSigner.h"
#import "SecStaticCode.h"
// LCPKCS12Parser 由本 target 的 Swift 代码提供（PKCS12Parser.swift），
// 这里引用 SLtool 的 Swift 生成头才能拿到它的 ObjC 声明。
#import "SLtool-Swift.h"
#import <libkern/OSByteOrder.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>
#import <errno.h>
#import <stdio.h>
#import <string.h>
#import "AppleCerts.h"

CFArrayRef SecCertificateCopyOrganizationalUnit(SecCertificateRef certificate);
CFAbsoluteTime SecCertificateNotValidAfter(SecCertificateRef certificate);

static NSError *securityError(OSStatus status, NSString *operation) {
    NSString *message = CFBridgingRelease(SecCopyErrorMessageString(status, NULL));
    NSString *description = [NSString stringWithFormat:@"%@ (%@)", operation, message ?: @(status)];
    return [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:@{NSLocalizedDescriptionKey: description}];
}

static bool appleG3Installed = false;
static void installAppleDevelopmentIntermediate(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id intermediate;
        
        CFDataRef data = (__bridge CFDataRef)(CFBridgingRelease(CFDataCreateWithBytesNoCopy(NULL, Apple_Worldwide_Developer_Relations_Certification_Authority_G3, sizeof(Apple_Worldwide_Developer_Relations_Certification_Authority_G3), kCFAllocatorNull)));

        intermediate = CFBridgingRelease(SecCertificateCreateWithData(NULL, data));

        if (intermediate) {
            NSDictionary *query = @{
                (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                (__bridge id)kSecValueRef: intermediate
            };
            OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
            if (status != errSecSuccess && status != errSecDuplicateItem) {
                NSLog(@"[LC] %@", securityError(status, @"Could not import the Apple development intermediate"));
            }
        }
        appleG3Installed = true;
    });
}

static BOOL slIsSigningChainError(OSStatus status) {
    // errSecInternalComponent / errSecCSInternalError(-67048)：签名子系统拿不到完整证书链，
    // 或正在读的旧签名结构已经不被 Security.framework 接受。
    return status == errSecInternalComponent || status == (OSStatus)-67048;
}

static BOOL slIsMalformedSignatureError(OSStatus status) {
    // 旧签名块损坏时的几种典型返回。统一先剥掉旧签名再重签，不能只装中间证书。
    return status == (OSStatus)-67048 ||  // errSecCSInternalError
           status == (OSStatus)-67049 ||  // errSecCSBadObjectFormat
           status == (OSStatus)-67045 ||  // errSecCSSignatureInvalid
           status == (OSStatus)-67061 ||  // errSecCSSignatureFailed
           status == (OSStatus)-67057;    // errSecCSResourcesNotSealed
}

static uint32_t slReadLE32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint32_t slReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static uint64_t slReadBE64(const uint8_t *p) {
    return ((uint64_t)slReadBE32(p) << 32) | (uint64_t)slReadBE32(p + 4);
}

static void slWriteLE32(uint8_t *p, uint32_t value) {
    p[0] = (uint8_t)(value & 0xff);
    p[1] = (uint8_t)((value >> 8) & 0xff);
    p[2] = (uint8_t)((value >> 16) & 0xff);
    p[3] = (uint8_t)((value >> 24) & 0xff);
}

/// 从单个 Mach-O 切片里摘掉 LC_CODE_SIGNATURE。
/// 不截断文件：旧签名区留在新签名之前，只会被当成代码页重新哈希，功能无损。
static BOOL slStripSignatureInSlice(uint8_t *bytes, NSUInteger total, NSUInteger sliceOff, NSUInteger sliceLen) {
    if (sliceOff > total || sliceLen < 32 || sliceLen > total - sliceOff) return NO;
    uint8_t *slice = bytes + sliceOff;
    if (slReadLE32(slice) != 0xfeedfacf) return NO; // MH_MAGIC_64

    uint32_t ncmds = slReadLE32(slice + 16);
    uint32_t sizeofcmds = slReadLE32(slice + 20);
    if (sizeofcmds > sliceLen - 32) return NO;

    NSUInteger cur = sliceOff + 32;
    NSUInteger end = cur + sizeofcmds;
    for (uint32_t i = 0; i < ncmds && cur + 8 <= end; i++) {
        uint32_t cmd = slReadLE32(bytes + cur);
        uint32_t cmdsize = slReadLE32(bytes + cur + 4);
        if (cmdsize < 8 || cmdsize > end - cur) break;
        if (cmd == 0x1d) { // LC_CODE_SIGNATURE
            memmove(bytes + cur, bytes + cur + cmdsize, end - (cur + cmdsize));
            slWriteLE32(slice + 16, ncmds - 1);
            slWriteLE32(slice + 20, sizeofcmds - cmdsize);
            return YES;
        }
        cur += cmdsize;
    }
    return NO;
}

/// 兜底：系统 SecCodeSigner 的 remove 也读不动坏签名时，直接改 Mach-O 头。
static BOOL stripCodeSignatureLoadCommand(NSURL *url) {
    NSData *original = [NSData dataWithContentsOfFile:url.path options:NSDataReadingMappedIfSafe error:NULL];
    if (original.length < 32) return NO;

    NSMutableData *mutable = [original mutableCopy];
    uint8_t *bytes = (uint8_t *)mutable.mutableBytes;
    NSUInteger total = mutable.length;
    BOOL changed = NO;

    if (bytes[0] == 0xca && bytes[1] == 0xfe && bytes[2] == 0xba &&
        (bytes[3] == 0xbe || bytes[3] == 0xbf)) {
        BOOL is64 = (bytes[3] == 0xbf);
        NSUInteger entrySize = is64 ? 32 : 20;
        uint32_t count = slReadBE32(bytes + 4);
        if (8 <= total && (NSUInteger)count <= (total - 8) / entrySize) {
            for (uint32_t i = 0; i < count; i++) {
                const uint8_t *entry = bytes + 8 + (NSUInteger)i * entrySize;
                uint32_t cputype = slReadBE32(entry);
                // CPU_TYPE_ARM64 / CPU_TYPE_ARM64E，其它切片本来也不参与签名
                if (cputype != 0x0100000c && cputype != (uint32_t)0x8100000c) continue;
                uint64_t offset = is64 ? slReadBE64(entry + 8) : slReadBE32(entry + 8);
                uint64_t size = is64 ? slReadBE64(entry + 16) : slReadBE32(entry + 12);
                if (offset > total || size > total - offset) continue;
                changed |= slStripSignatureInSlice(bytes, total, (NSUInteger)offset, (NSUInteger)size);
            }
        }
    } else {
        changed = slStripSignatureInSlice(bytes, total, 0, total);
    }

    if (!changed) {
        return NO;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attributes = [fm attributesOfItemAtPath:url.path error:NULL];
    NSNumber *permissions = attributes[NSFilePosixPermissions] ?: @0755;
    NSString *temporary = [url.path stringByAppendingFormat:@".slstrip-%@", NSUUID.UUID.UUIDString];
    if (![mutable writeToFile:temporary atomically:YES]) return NO;
    [fm setAttributes:@{NSFilePosixPermissions: permissions} ofItemAtPath:temporary error:NULL];
    if (rename(temporary.fileSystemRepresentation, url.fileSystemRepresentation) != 0) {
        [fm removeItemAtPath:temporary error:NULL];
        return NO;
    }
    return YES;
}

/// 优先走系统 remove；失败（例如旧 SuperBlob 长度损坏）就手工摘掉 LC_CODE_SIGNATURE。
static BOOL removeExistingSignature(NSURL *url, NSDictionary *parameters) {
    SecCodeSignerRef stripper = NULL;
    OSStatus status = SecCodeSignerCreate((__bridge CFDictionaryRef)parameters, kSecCSRemoveSignature, &stripper);
    if (status == errSecSuccess) {
        SecStaticCodeRef code = NULL;
        status = SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)url, kSecCSDefaultFlags,
                                                           (__bridge CFDictionaryRef)@{}, &code);
        if (status == errSecSuccess) {
            CFErrorRef stripError = NULL;
            status = SecCodeSignerAddSignatureWithErrors(stripper, code, kSecCSDefaultFlags, &stripError);
            if (stripError) CFRelease(stripError);
            CFRelease(code);
        }
        CFRelease(stripper);
        if (status == errSecSuccess || status == errSecCSUnsigned) return YES;
    }
    return stripCodeSignatureLoadCommand(url);
}

static OSStatus signOnce(NSURL *url, NSDictionary *parameters, CFErrorRef *errorOut) {
    SecCodeSignerRef signer = NULL;
    OSStatus status = SecCodeSignerCreate((__bridge CFDictionaryRef)parameters, kSecCSDefaultFlags, &signer);
    if (status != errSecSuccess) return status;

    SecStaticCodeRef code = NULL;
    status = SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)url, kSecCSDefaultFlags,
                                                       (__bridge CFDictionaryRef)@{}, &code);
    if (status != errSecSuccess) {
        CFRelease(signer);
        return status;
    }

    status = SecCodeSignerAddSignatureWithErrors(signer, code, kSecCSDefaultFlags, errorOut);
    CFRelease(code);
    CFRelease(signer);
    return status;
}

static SecIdentityRef copyPKCS12Identity(NSData *data, NSString *password, NSError **error) CF_RETURNS_RETAINED {
    if (!data.length) {
        if (error) *error = securityError(errSecParam, @"Missing PKCS#12 data");
        return NULL;
    }

    NSError *parseError;
    SecIdentityRef identity = [LCPKCS12Parser identityWithData:data password:password ?: @"" error:&parseError];
    if (!identity && password.length) {
        // Existing certificate imports can have an empty password even when the store provides one.
        identity = [LCPKCS12Parser identityWithData:data password:@"" error:nil];
    }
    if (identity) {
        CFRetain(identity);
    } else if (error) {
        *error = parseError ?: securityError(errSecDecode, @"Could not parse the PKCS#12 signing identity");
    }
    return identity;
}

static BOOL isMachOExecutable(NSURL *url) {
    FILE *file = fopen(url.fileSystemRepresentation, "rb");
    if (!file) return NO;
    
    struct mach_header_64 header;
    size_t len = fread(&header, 1, sizeof(header), file);
    fclose(file);
    
    if (len >= sizeof(uint32_t) && header.magic == FAT_CIGAM) {
        return true;
    }
    // thin 64-bit Mach-O for the CPU only: GPU binaries such as Metal archives (cputype applegpu, 0x01000013) are data, not code, and have no room for a code signature
    return len == sizeof(header) && header.magic == MH_MAGIC_64 && header.cputype == CPU_TYPE_ARM64;

}

static NSArray<NSURL *> *nestedMachOFiles(NSURL *bundleURL, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    __block NSError *enumerationError;
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:bundleURL
                                        includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                           options:NSDirectoryEnumerationSkipsHiddenFiles
                                                      errorHandler:^BOOL(__unused NSURL *url, NSError *directoryError) {
        enumerationError = directoryError;
        return NO;
    }];
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSURL *url in enumerator) {
        NSNumber *isRegularFile;
        if (![url getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:error]) return nil;
        if (isRegularFile.boolValue && isMachOExecutable(url)) [files addObject:url];
    }
    if (enumerationError) {
        *error = enumerationError;
        return nil;
    }

    [files sortUsingComparator:^NSComparisonResult(NSURL *left, NSURL *right) {
        NSComparisonResult depthOrder = [@(right.pathComponents.count) compare:@(left.pathComponents.count)];
        return depthOrder == NSOrderedSame ? [left.path compare:right.path] : depthOrder;
    }];
    return files;
}

static NSError *applySignature(NSURL *url, NSDictionary *parameters) {
    // 旧版本（zsign / CodeSignKit）在 framework 里留下的签名块可能已经损坏。
    // SecCodeSigner 直接重签会报 -67048/-67049，所以无条件先剥掉旧签名。
    removeExistingSignature(url, parameters);

    CFErrorRef signingError = NULL;
    OSStatus status = signOnce(url, parameters, &signingError);

    // 证书链不完整：装一次 Apple G3 中间证书，重建 signer/code 后重试。
    if (slIsSigningChainError(status) && !appleG3Installed) {
        if (signingError) { CFRelease(signingError); signingError = NULL; }
        installAppleDevelopmentIntermediate();
        removeExistingSignature(url, parameters);
        status = signOnce(url, parameters, &signingError);
    }

    // 仍然读旧签名失败：走 Mach-O 层兜底，手工摘掉 LC_CODE_SIGNATURE 再签一次。
    if (slIsMalformedSignatureError(status)) {
        if (signingError) { CFRelease(signingError); signingError = NULL; }
        stripCodeSignatureLoadCommand(url);
        status = signOnce(url, parameters, &signingError);
    }

    NSError *error = CFBridgingRelease(signingError);
    return status == errSecSuccess ? nil : (error ?: securityError(status, @"Could not sign the executable"));
}

static NSError *signFile(NSURL *url, NSDictionary *parameters) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *directory = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:
                        [@".lc-sign-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
    NSError *error;
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:nil error:&error]) return error;

    // Replace the original with a newly signed inode so the kernel discards its cached signature.
    NSURL *copy = [directory URLByAppendingPathComponent:url.lastPathComponent isDirectory:NO];
    if ([fm copyItemAtURL:url toURL:copy error:&error]) {
        error = applySignature(copy, parameters);
        if (!error && rename(copy.fileSystemRepresentation, url.fileSystemRepresentation) != 0) {
            error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        }
    }
    [fm removeItemAtURL:directory error:nil];
    return error;
}

static void signFiles(NSArray<NSURL *> *files, NSData *data, NSString *password, NSProgress *progress,
                      void (^completion)(BOOL, NSError *)) {
    NSError *error;
    SecIdentityRef identity = copyPKCS12Identity(data, password, &error);
    if (!identity) {
        completion(NO, error);
        return;
    }

    NSDictionary *parameters = @{
        (__bridge id)kSecCodeSignerIdentity: CFBridgingRelease(identity),
        (__bridge id)kSecCodeSignerIdentifier: NSBundle.mainBundle.bundleIdentifier
    };
    progress.totalUnitCount = files.count;
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    for (NSURL *url in files) {
        @autoreleasepool {
            NSError *fileError = signFile(url, parameters);
            if (fileError) {
                [failures addObject:[NSString stringWithFormat:@"%@: %@", url.path, fileError.localizedDescription]];
            }
            progress.completedUnitCount++;
        }
    }

    if (failures.count) {
        completion(NO, [NSError errorWithDomain:NSOSStatusErrorDomain code:errSecCSUnsigned
                                        userInfo:@{NSLocalizedDescriptionKey: [failures componentsJoinedByString:@"\n"]}]);
    } else {
        completion(YES, nil);
    }
}

@implementation SecuritySigner

+ (NSProgress *)signWithAppURL:(NSURL *)appURL key:(NSData *)key pass:(NSString *)pass completionHandler:(void (^)(BOOL, NSError *))completionHandler {
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error;
        NSArray<NSURL *> *files = nestedMachOFiles(appURL, &error);
        if (!files.count) {
            completionHandler(NO, error ?: securityError(errSecCSNoMainExecutable, @"No Mach-O executables found"));
            return;
        }
        signFiles(files, key, pass, progress, completionHandler);
    });
    return progress;
}

+ (NSProgress *)signWithFileURLs:(NSArray<NSURL *> *)fileURLs key:(NSData *)key pass:(NSString *)pass completionHandler:(void (^)(BOOL, NSError *))completionHandler {
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:fileURLs.count];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        signFiles(fileURLs, key, pass, progress, completionHandler);
    });
    return progress;
}

+ (BOOL)adhocSignMachOAtPath:(NSURL *)fileURL bundleId:(NSString *)bundleId entitlementData:(NSData *)entitlementData {
    uint32_t header[] = {OSSwapHostToBigInt32(0xFADE7171), OSSwapHostToBigInt32((uint32_t)(2 * sizeof(uint32_t) + entitlementData.length))};
    NSMutableData *blob = [NSMutableData dataWithBytes:header length:sizeof(header)];
    [blob appendData:entitlementData];

    NSError *error = applySignature(fileURL, @{
        (__bridge id)kSecCodeSignerIdentifier: bundleId ?: @"",
        (__bridge id)kSecCodeSignerIdentity: NSNull.null,
        (__bridge id)kSecCodeSignerEntitlements: blob
    });
    if (error) NSLog(@"[LC] %@", error);
    return error == nil;
}

@end

@implementation LCCertWrapper {
    id _certificate;
}

+ (instancetype)certificateWithPKCS12Data:(NSData *)data password:(NSString *)password error:(NSError **)error {
    SecIdentityRef identity = copyPKCS12Identity(data, password, error);
    if (!identity) return nil;

    SecCertificateRef certificate = NULL;
    OSStatus status = SecIdentityCopyCertificate(identity, &certificate);
    CFRelease(identity);
    if (status != errSecSuccess) {
        if (error) *error = securityError(status, @"Could not read the signing certificate");
        return nil;
    }

    LCCertWrapper *wrapper = [self alloc];
    wrapper->_certificate = CFBridgingRelease(certificate);
    return wrapper;
}

- (NSString *)organizationalUnit {
    NSArray *units = CFBridgingRelease(SecCertificateCopyOrganizationalUnit((__bridge SecCertificateRef)_certificate));
    return [units.firstObject isKindOfClass:NSString.class] ? units.firstObject : nil;
}

- (NSDate *)notValidAfter {
    return [NSDate dateWithTimeIntervalSinceReferenceDate:SecCertificateNotValidAfter((__bridge SecCertificateRef)_certificate)];
}

- (BOOL)checkValidityWithError:(NSError **)error {
    CFDataRef data = (__bridge CFDataRef)(CFBridgingRelease(CFDataCreateWithBytesNoCopy(NULL, Apple_Worldwide_Developer_Relations_Certification_Authority_G3, sizeof(Apple_Worldwide_Developer_Relations_Certification_Authority_G3), kCFAllocatorNull)));

    id intermediate = CFBridgingRelease(SecCertificateCreateWithData(NULL, data));
    
    NSArray *certificates = intermediate ? @[_certificate, intermediate] : @[_certificate];
    id basicPolicy = CFBridgingRelease(SecPolicyCreateBasicX509());
    // 1 << 5 = kSecRevocationOnlineCheck
    id revocationPolicy = CFBridgingRelease(SecPolicyCreateRevocation(kSecRevocationRequirePositiveResponse | (1 << 5)));
    NSArray *policies = @[basicPolicy, revocationPolicy];
    SecTrustRef trust = NULL;
    OSStatus status = SecTrustCreateWithCertificates((__bridge CFArrayRef)certificates, (__bridge CFArrayRef)policies, &trust);
    if (status != errSecSuccess) {
        if (error) *error = securityError(status, @"Could not create the signing certificate trust");
        return NO;
    }

    SecTrustSetNetworkFetchAllowed(trust, true);
    CFErrorRef trustError = NULL;
    BOOL valid = SecTrustEvaluateWithError(trust, &trustError);
    NSError *evaluationError = CFBridgingRelease(trustError);
    CFRelease(trust);
    if (!valid && error) *error = evaluationError;
    return valid;
}

@end
