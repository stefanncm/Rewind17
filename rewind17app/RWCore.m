// RWCore: everything Rewind17 does that isn't UI.
#import "RWCore.h"
#import "RWZip.h"
#import <spawn.h>
#import <errno.h>
#import <string.h>
#import <unistd.h>
#import <sys/sysctl.h>
#import <sys/wait.h>

extern char **environ;

#pragma mark - Package

@implementation RWPackage
- (NSArray<NSArray<NSString *> *> *)dependencyGroups {
    NSMutableArray *groups = [NSMutableArray array];
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    for (NSString *field in @[@"Pre-Depends", @"Depends"]) {
        NSString *value = self.fields[field];
        if (!value.length) continue;
        for (NSString *part in [value componentsSeparatedByString:@","]) {
            NSMutableArray *alts = [NSMutableArray array];
            for (NSString *alt in [part componentsSeparatedByString:@"|"]) {
                NSString *n = alt;
                NSRange r = [n rangeOfString:@"("];
                if (r.location != NSNotFound) n = [n substringToIndex:r.location];
                r = [n rangeOfString:@"["];
                if (r.location != NSNotFound) n = [n substringToIndex:r.location];
                n = [n stringByTrimmingCharactersInSet:ws];
                r = [n rangeOfString:@":"];
                if (r.location != NSNotFound) n = [n substringToIndex:r.location];
                n = n.lowercaseString;
                if (n.length) [alts addObject:n];
            }
            if (alts.count) [groups addObject:alts];
        }
    }
    return groups;
}
@end

@implementation RWBackupInfo
@end

@implementation RWRelation
@end

#pragma mark - Debian versions

static int RWVerOrder(char c) {
    if (c >= '0' && c <= '9') return 0;
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) return c;
    if (c == '~') return -1;
    if (c) return c + 256;
    return 0;
}

// dpkg's verrevcmp
static int RWVerRevCmp(const char *a, const char *b) {
    if (!a) a = "";
    if (!b) b = "";
    while (*a || *b) {
        int firstDiff = 0;
        while ((*a && !(*a >= '0' && *a <= '9')) || (*b && !(*b >= '0' && *b <= '9'))) {
            int ac = RWVerOrder(*a), bc = RWVerOrder(*b);
            if (ac != bc) return ac - bc;
            a++; b++;
        }
        while (*a == '0') a++;
        while (*b == '0') b++;
        while ((*a >= '0' && *a <= '9') && (*b >= '0' && *b <= '9')) {
            if (!firstDiff) firstDiff = *a - *b;
            a++; b++;
        }
        if (*a >= '0' && *a <= '9') return 1;
        if (*b >= '0' && *b <= '9') return -1;
        if (firstDiff) return firstDiff;
    }
    return 0;
}

static void RWSplitVersion(NSString *v, long *epoch, NSString **upstream, NSString **revision) {
    *epoch = 0;
    NSRange c = [v rangeOfString:@":"];
    if (c.location != NSNotFound) { *epoch = [[v substringToIndex:c.location] integerValue]; v = [v substringFromIndex:c.location + 1]; }
    NSRange d = [v rangeOfString:@"-" options:NSBackwardsSearch];
    if (d.location != NSNotFound) { *upstream = [v substringToIndex:d.location]; *revision = [v substringFromIndex:d.location + 1]; }
    else { *upstream = v; *revision = @""; }
}

#pragma mark - Core

static NSString *gLogPath = nil;   // log file of the running job
static BOOL gLogPaused = NO;       // the helper writes the file itself meanwhile

static void RWAppendToLog(NSString *line) {
    if (!gLogPath || gLogPaused) return;
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!h) return;
    [h seekToEndOfFile];
    [h writeData:[[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

@implementation RWCore

+ (NSString *)jbroot {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        // The app lives in <jbroot>/Applications/rewind17.app
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        NSRange r = [bundle rangeOfString:@"/Applications/" options:NSBackwardsSearch];
        if (r.location != NSNotFound && r.location > 0) {
            NSString *candidate = [bundle substringToIndex:r.location];
            if ([fm fileExistsAtPath:[candidate stringByAppendingPathComponent:@"var/lib/dpkg/status"]]) root = candidate;
        }
        if (!root) {
            NSString *base = @"/var/containers/Bundle/Application";
            for (NSString *d in [fm contentsOfDirectoryAtPath:base error:nil]) {
                if (![d hasPrefix:@".jbroot-"]) continue;
                NSString *candidate = [base stringByAppendingPathComponent:d];
                if ([fm fileExistsAtPath:[candidate stringByAppendingPathComponent:@"var/lib/dpkg/status"]]) { root = candidate; break; }
            }
        }
        if (!root && [fm fileExistsAtPath:@"/var/jb/var/lib/dpkg/status"]) root = @"/var/jb";
        if (!root) root = @"";
    });
    return root;
}

+ (NSString *)jb:(NSString *)path { return [[self jbroot] stringByAppendingString:path]; }
+ (NSString *)backupsDir { return @"/var/mobile/Documents/rewind17"; }
+ (void)moveOldBackupsFolder {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = @"/var/mobile/Documents";
    NSArray *names = [fm contentsOfDirectoryAtPath:docs error:nil];
    if (![names containsObject:@"Rewind17"]) return;
    NSString *old = [docs stringByAppendingPathComponent:@"Rewind17"], *now = [self backupsDir];
    if ([names containsObject:@"rewind17"]) {
        for (NSString *f in [fm contentsOfDirectoryAtPath:old error:nil])
            [fm moveItemAtPath:[old stringByAppendingPathComponent:f] toPath:[now stringByAppendingPathComponent:f] error:nil];
        [fm removeItemAtPath:old error:nil];
    } else {
        // through a temporary name, so it also works where names ignore case
        NSString *tmp = [docs stringByAppendingPathComponent:@".rewind17-move"];
        if ([fm moveItemAtPath:old toPath:tmp error:nil]) [fm moveItemAtPath:tmp toPath:now error:nil];
    }
}
+ (NSString *)workDir { return @"/var/mobile/Documents/rewind17/.work"; }
+ (NSString *)helperPath { return [self jb:@"/usr/libexec/rewind17helper"]; }

+ (NSString *)jailbreakType {
    NSString *root = [self jbroot];
    if ([root containsString:@"/.jbroot-"]) return @"roothide";
    if (root.length) return @"rootless";
    return @"unknown";
}

+ (NSString *)packageArchitecture {
    return [[self jailbreakType] isEqualToString:@"rootless"] ? @"iphoneos-arm64" : @"iphoneos-arm64e";
}

#pragma mark Packages

static NSDictionary<NSString *, NSString *> *RWParseFields(NSString *paragraph) {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    NSString *key = nil;
    for (NSString *line in [paragraph componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        unichar c = [line characterAtIndex:0];
        if ((c == ' ' || c == '\t') && key) {
            fields[key] = [NSString stringWithFormat:@"%@\n%@", fields[key], line];
            continue;
        }
        NSRange r = [line rangeOfString:@":"];
        if (r.location == NSNotFound) continue;
        key = [line substringToIndex:r.location];
        fields[key] = [[line substringFromIndex:r.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
    return fields;
}

static BOOL RWIsBaseId(NSString *ident) {
    static NSSet *exact;
    static NSArray *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exact = [NSSet setWithArray:@[@"ellekit", @"mobilesubstrate", @"libroot", @"libroot-dopamine", @"dopamine",
                                       @"rootlesshooks", @"roothide", @"org.coolstar.sileo", @"org.coolstar.sileonightly",
                                       @"sileo", @"xyz.willy.zebra", @"firmware", @"apt", @"dpkg", @"bash", @"coreutils",
                                       @"com.stefanncm.rewind17"]];
        prefixes = @[@"cy+", @"gsc.", @"roothide-", @"dopamine-", @"libroot", @"ellekit"];   // not com.roothide.: Patcher etc. are added later
    });
    if ([exact containsObject:ident]) return YES;
    for (NSString *p in prefixes) if ([ident hasPrefix:p]) return YES;
    return NO;
}

// Packages a fresh Dopamine RootHide install already has (its bootstrap). A dependency on one of
// these is not backed up; every other dependency an installed tweak needs is.
static NSSet<NSString *> *RWDefaultPackages(void) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithArray:@[
        @"com.roothide.manager", @"org.coolstar.sileo", @"dopamine-basebin-link", @"libkrw0-dopamine", @"zsh",
        @"libssl3", @"ncurses-term", @"procursus-keyring", @"profile.d", @"sed", @"shell-cmds", @"shshd",
        @"snaputil", @"sudo", @"system-cmds", @"tar", @"uikittools", @"vi", @"libpam-modules", @"libpam2",
        @"libpcre1", @"libpcre2-8-0", @"libreadline8", @"libtasn1-6", @"libunistring5", @"libxxhash0", @"libz-ng2",
        @"libzstd1", @"ncurses-bin", @"libgcrypt20", @"libgmp10", @"libgnutls30", @"libgpg-error0", @"libhogweed6",
        @"libidn2-0", @"libintl8", @"libiosexec1", @"libkrw0", @"liblz4-1", @"liblzma5", @"libmd0", @"libncursesw6",
        @"libnettle8", @"libnpth0", @"libp11-kit0", @"dpkg", @"essential", @"file-cmds", @"findutils", @"gpgv",
        @"grep", @"havoc-keyring", @"launchctl", @"libapt-pkg6.0", @"libassuan0", @"libcrypt2", @"libdimentio0",
        @"libedit0", @"libffi8", @"apt", @"base", @"bash", @"ca-certificates", @"chariz-keyring", @"coreutils",
        @"darwintools", @"dash", @"debianutils", @"diffutils", @"diskdev-cmds", @"libbrotli1", @"libplist3", @"ldid",
        @"roothide"
        ]];
    });
    return set;
}

// Never copied to another device: the default packages above, the per-device firmware package,
// and virtual cy+ / gsc. names.
static BOOL RWNeverBackUp(RWPackage *p) {
    NSString *ident = p.identifier;
    if ([ident isEqualToString:@"firmware"] || [ident hasPrefix:@"cy+"] || [ident hasPrefix:@"gsc."]) return YES;
    return [RWDefaultPackages() containsObject:ident];
}

static NSSet<NSString *> *RWAutoInstalled(void) {
    NSString *text = [NSString stringWithContentsOfFile:[RWCore jb:@"/var/lib/apt/extended_states"] encoding:NSUTF8StringEncoding error:nil];
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *para in [text componentsSeparatedByString:@"\n\n"]) {
        NSDictionary *f = RWParseFields(para);
        if ([f[@"Auto-Installed"] isEqualToString:@"1"] && f[@"Package"]) [set addObject:f[@"Package"]];
    }
    return set;
}

// Files a package installed, as paths inside jbroot (rootless "/var/jb/..." prefixes are removed).
+ (NSArray<NSString *> *)filesOfPackage:(NSString *)identifier {
    NSString *dir = [self jb:@"/var/lib/dpkg/info"];
    NSString *text = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:[identifier stringByAppendingString:@".list"]]
                                               encoding:NSUTF8StringEncoding error:nil];
    if (!text) {
        NSString *prefix = [identifier stringByAppendingString:@":"];
        for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil])
            if ([f hasPrefix:prefix] && [f hasSuffix:@".list"]) {
                text = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:f] encoding:NSUTF8StringEncoding error:nil];
                break;
            }
    }
    BOOL rootless = [[self jailbreakType] isEqualToString:@"rootless"];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *path = line;
        if (![path hasPrefix:@"/"] || [path isEqualToString:@"/."]) continue;
        if (rootless) {
            if (![path hasPrefix:@"/var/jb/"]) continue;          // "/var", "/var/jb" and anything outside jbroot
            path = [path substringFromIndex:7];
        }
        [out addObject:path];
    }
    return out;
}

// An app bundle anywhere in the package: /Applications/Filza.app/..., /Library/Airaw/Airaw.app/...
// (.appex extensions and .bundle settings panes don't count)
static BOOL RWIsAppPath(NSString *file) {
    for (NSString *part in file.pathComponents)
        if (part.length > 4 && [part.lowercaseString hasSuffix:@".app"]) return YES;
    return NO;
}

+ (NSDictionary<NSString *, RWPackage *> *)installedPackages {
    NSString *status = [NSString stringWithContentsOfFile:[self jb:@"/var/lib/dpkg/status"] encoding:NSUTF8StringEncoding error:nil];
    status = [status stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    NSSet *autos = RWAutoInstalled();
    NSArray *tweakDirs = @[@"/Library/MobileSubstrate/DynamicLibraries/", @"/Library/TweakInject/", @"/usr/lib/TweakInject/",
                           @"/Library/PreferenceBundles/", @"/Library/PreferenceLoader/", @"/Library/Themes/",
                           @"/Applications/", @"/Library/Application Support/", @"/Library/Frameworks/",
                           // Control Center modules (CCSupport toggles, CCDND...), widgets and switches
                           @"/Library/ControlCenter/Bundles/", @"/Library/ControlCenter/", @"/Library/Activator/",
                           @"/Library/Flipswitch/", @"/Library/SnowBoard/", @"/Library/LaunchDaemons/"];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *para in [status componentsSeparatedByString:@"\n\n"]) {
        NSDictionary<NSString *, NSString *> *f = RWParseFields(para);
        NSString *ident = f[@"Package"];
        if (!ident.length || ![f[@"Status"] hasSuffix:@" installed"]) continue;
        RWPackage *p = [RWPackage new];
        p.identifier = ident;
        p.name = f[@"Name"].length ? f[@"Name"] : ident;
        p.version = f[@"Version"] ?: @"";
        p.section = f[@"Section"] ?: @"";
        p.architecture = f[@"Architecture"] ?: @"";
        p.maintainer = f[@"Maintainer"] ?: @"";
        NSString *desc = f[@"Description"] ?: @"";
        p.summary = [desc componentsSeparatedByString:@"\n"].firstObject ?: @"";
        p.paragraph = [para stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
        p.fields = f;
        p.autoInstalled = [autos containsObject:ident];
        NSString *prio = [f[@"Priority"] lowercaseString];
        // Part of the jailbreak: what a fresh Dopamine install already has (the default list) and the core
        // packages. Procursus packages you added later (gawk, plutil, libxar1...) are not: they get backed up.
        p.isBase = RWIsBaseId(ident) || RWNeverBackUp(p) || [[f[@"Essential"] lowercaseString] isEqualToString:@"yes"] ||
                   [prio isEqualToString:@"required"];
        if (!p.isBase) {
            for (NSString *file in [self filesOfPackage:ident]) {
                if (RWIsAppPath(file)) { p.hasApp = YES; p.isTweak = YES; break; }   // Filza, Airaw...
                if (!p.isTweak)
                    for (NSString *d in tweakDirs) if ([file hasPrefix:d] && file.length > d.length) { p.isTweak = YES; break; }
            }
        }
        // cracks (iCleaner Pro Crack, Filza Crack...) and packages filed under Applications are treated like apps
        NSString *sect = p.section.lowercaseString;
        if (!p.isBase && ([ident.lowercaseString containsString:@"crack"] || [p.name.lowercaseString containsString:@"crack"] ||
                          [sect hasPrefix:@"app"] || [sect isEqualToString:@"applications"])) {
            p.hasApp = YES; p.isTweak = YES;
        }
        out[ident] = p;
    }
    return out;
}

+ (NSArray<NSString *> *)dependenciesOf:(NSArray<NSString *> *)ids installed:(NSDictionary<NSString *, RWPackage *> *)installed {
    NSMutableDictionary *provides = [NSMutableDictionary dictionary];
    for (RWPackage *p in installed.allValues) {
        for (NSString *prov in [p.fields[@"Provides"] componentsSeparatedByString:@","]) {
            NSString *n = prov;
            NSRange r = [n rangeOfString:@"("];
            if (r.location != NSNotFound) n = [n substringToIndex:r.location];
            n = [n stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
            if (n.length && !provides[n]) provides[n] = p.identifier;
        }
    }
    for (NSString *ident in installed) provides[ident] = ident;

    NSMutableSet *seen = [NSMutableSet setWithArray:ids];
    NSMutableArray *queue = [ids mutableCopy], *result = [NSMutableArray array];
    while (queue.count) {
        RWPackage *p = installed[queue.firstObject];
        [queue removeObjectAtIndex:0];
        for (NSArray *alts in p.dependencyGroups) {
            NSString *resolved = nil;
            for (NSString *a in alts) if ((resolved = provides[a])) break;
            if (!resolved || [seen containsObject:resolved]) continue;
            [seen addObject:resolved];
            RWPackage *d = installed[resolved];
            if (!d || RWNeverBackUp(d)) continue;
            [result addObject:resolved];
            [queue addObject:resolved];
        }
    }
    return [result sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
}

+ (int)compareVersion:(NSString *)a with:(NSString *)b {
    long ea, eb;
    NSString *ua, *ra, *ub, *rb;
    RWSplitVersion(a ?: @"", &ea, &ua, &ra);
    RWSplitVersion(b ?: @"", &eb, &ub, &rb);
    if (ea != eb) return ea < eb ? -1 : 1;
    int r = RWVerRevCmp(ua.UTF8String, ub.UTF8String);
    if (r) return r;
    return RWVerRevCmp(ra.UTF8String, rb.UTF8String);
}

// "name:arch (op version)" -> name, op, version
static void RWParseAlt(NSString *alt, NSString **name, NSString **op, NSString **version) {
    NSString *t = [alt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    *op = nil; *version = nil;
    NSRange open = [t rangeOfString:@"("];
    NSString *n = open.location == NSNotFound ? t : [t substringToIndex:open.location];
    if (open.location != NSNotFound) {
        NSRange close = [t rangeOfString:@")" options:0 range:NSMakeRange(open.location, t.length - open.location)];
        NSString *inside = [t substringWithRange:NSMakeRange(open.location + 1, (close.location == NSNotFound ? t.length : close.location) - open.location - 1)];
        inside = [inside stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSUInteger i = 0;
        while (i < inside.length && [@"<>=" rangeOfString:[inside substringWithRange:NSMakeRange(i, 1)]].location != NSNotFound) i++;
        *op = [inside substringToIndex:i];
        *version = [[inside substringFromIndex:i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
    n = [[n stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsSeparatedByString:@":"].firstObject.lowercaseString;
    *name = n ?: @"";
}

static BOOL RWVersionMeets(NSString *have, NSString *op, NSString *want) {
    if (!op.length || !want.length) return YES;
    int c = [RWCore compareVersion:have with:want];
    if ([op isEqualToString:@">="] || [op isEqualToString:@">"]) return c >= 0;
    if ([op isEqualToString:@"<="] || [op isEqualToString:@"<"]) return c <= 0;
    if ([op isEqualToString:@">>"]) return c > 0;
    if ([op isEqualToString:@"<<"]) return c < 0;
    if ([op isEqualToString:@"="]) return c == 0;
    return YES;
}

// name -> @[@[providerId, providedVersion or @""]]
static NSDictionary<NSString *, NSArray *> *RWProvidesMap(NSDictionary<NSString *, RWPackage *> *installed) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (RWPackage *p in installed.allValues) {
        for (NSString *part in [p.fields[@"Provides"] componentsSeparatedByString:@","]) {
            NSString *n, *op, *v;
            RWParseAlt(part, &n, &op, &v);
            if (!n.length) continue;
            NSMutableArray *list = map[n] ?: [NSMutableArray array];
            [list addObject:@[p.identifier, v ?: @""]];
            map[n] = list;
        }
    }
    return map;
}

+ (NSArray<RWRelation *> *)relations:(NSString *)field ofPackage:(RWPackage *)p installed:(NSDictionary<NSString *, RWPackage *> *)installed {
    NSString *value = p.fields[field];
    if (!value.length) return @[];
    NSDictionary *provides = RWProvidesMap(installed);
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *group in [value componentsSeparatedByString:@","]) {
        NSString *text = [[group stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!text.length) continue;
        RWRelation *r = [RWRelation new];
        r.text = text;
        for (NSString *alt in [text componentsSeparatedByString:@"|"]) {
            NSString *n, *op, *v;
            RWParseAlt(alt, &n, &op, &v);
            if (!n.length) continue;
            RWPackage *direct = installed[n];
            if (direct) {
                if (RWVersionMeets(direct.version, op, v)) { r.satisfied = YES; r.satisfiedBy = direct.identifier; r.note = nil; break; }
                if (!r.note) { r.satisfiedBy = direct.identifier; r.note = [NSString stringWithFormat:@"%@ %@ is installed, but this needs %@ %@", direct.name, direct.version, op, v]; }
            }
            for (NSArray *pv in provides[n]) {
                NSString *pid = pv[0], *pver = pv[1];
                if ([pid isEqualToString:p.identifier]) continue;
                BOOL ok = !op.length || (pver.length && RWVersionMeets(pver, op, v));
                if (ok) { r.satisfied = YES; r.satisfiedBy = pid; r.via = n; r.note = nil; break; }
                if (!r.note) {
                    r.satisfiedBy = pid; r.via = n;
                    r.note = pver.length ? [NSString stringWithFormat:@"%@ provides %@ %@, but this needs %@ %@", installed[pid].name, n, pver, op, v]
                                         : [NSString stringWithFormat:@"%@ provides %@ without a version, but this needs %@ %@", installed[pid].name, n, op, v];
                }
            }
            if (r.satisfied) break;
        }
        if (!r.satisfied && !r.note) r.satisfiedBy = nil;
        [out addObject:r];
    }
    return out;
}

+ (NSArray<NSDictionary *> *)packagesNeeding:(RWPackage *)p installed:(NSDictionary<NSString *, RWPackage *> *)installed {
    NSMutableSet *names = [NSMutableSet setWithObject:p.identifier];
    for (NSString *part in [p.fields[@"Provides"] componentsSeparatedByString:@","]) {
        NSString *n, *op, *v;
        RWParseAlt(part, &n, &op, &v);
        if (n.length) [names addObject:n];
    }
    NSMutableArray *out = [NSMutableArray array];
    for (RWPackage *q in installed.allValues) {
        if ([q.identifier isEqualToString:p.identifier]) continue;
        for (NSString *field in @[@"Pre-Depends", @"Depends"]) {
            NSString *hit = nil;
            for (NSString *group in [q.fields[field] componentsSeparatedByString:@","])
                for (NSString *alt in [group componentsSeparatedByString:@"|"]) {
                    NSString *n, *op, *v;
                    RWParseAlt(alt, &n, &op, &v);
                    if ([names containsObject:n]) { hit = n; break; }
                }
            if (hit) {
                [out addObject:@{ @"package": q, @"field": field, @"via": [hit isEqualToString:p.identifier] ? @"" : hit }];
                break;
            }
        }
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [((RWPackage *)a[@"package"]).name caseInsensitiveCompare:((RWPackage *)b[@"package"]).name];
    }];
    return out;
}

+ (BOOL)isDependency:(RWPackage *)p needed:(NSSet<NSString *> *)needed {
    return p && !p.isBase && !p.hasApp && !RWNeverBackUp(p) && [needed containsObject:p.identifier];
}

+ (NSSet<NSString *> *)idsNeededByOthers:(NSDictionary<NSString *, RWPackage *> *)installed {
    NSDictionary *provides = RWProvidesMap(installed);
    NSMutableSet *out = [NSMutableSet set];
    for (RWPackage *q in installed.allValues) {
        for (NSString *field in @[@"Pre-Depends", @"Depends"]) {
            for (NSString *group in [q.fields[field] componentsSeparatedByString:@","]) {
                for (NSString *alt in [group componentsSeparatedByString:@"|"]) {
                    NSString *n, *op, *v;
                    RWParseAlt(alt, &n, &op, &v);
                    if (!n.length) continue;
                    if (installed[n] && ![n isEqualToString:q.identifier]) { [out addObject:n]; break; }
                    NSArray *pv = provides[n];
                    if (pv.count) {
                        for (NSArray *e in pv) if (![e[0] isEqualToString:q.identifier]) [out addObject:e[0]];
                        break;
                    }
                }
            }
        }
    }
    return out;
}

static void RWCollectDefaults(id obj, NSMutableSet *out) {
    if ([obj isKindOfClass:NSDictionary.class]) {
        [(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if ([k isEqual:@"defaults"] && [v isKindOfClass:NSString.class]) [out addObject:v];
            else RWCollectDefaults(v, out);
        }];
    } else if ([obj isKindOfClass:NSArray.class]) {
        for (id v in (NSArray *)obj) RWCollectDefaults(v, out);
    }
}

// Preference domains a package uses: its id, its PreferenceBundles' ids and defaults, and plists it ships.
+ (NSSet<NSString *> *)preferenceDomainsOf:(NSString *)ident {
    NSMutableSet<NSString *> *domains = [NSMutableSet setWithObject:ident];
        for (NSString *file in [self filesOfPackage:ident]) {
            if (![file.pathExtension.lowercaseString isEqualToString:@"plist"]) continue;
            if ([file hasPrefix:@"/Library/PreferenceBundles/"] || [file hasPrefix:@"/Library/PreferenceLoader/Preferences/"]) {
                id plist = (id)[NSDictionary dictionaryWithContentsOfFile:[self jb:file]];
                if (!plist) plist = (id)[NSArray arrayWithContentsOfFile:[self jb:file]];
                if ([file hasSuffix:@"/Info.plist"] && [plist isKindOfClass:NSDictionary.class]) {
                    NSString *bid = plist[@"CFBundleIdentifier"];
                    if ([bid isKindOfClass:NSString.class]) [domains addObject:bid];
                } else {
                    RWCollectDefaults(plist, domains);
                }
            } else if ([file hasPrefix:@"/var/mobile/Library/Preferences/"]) {
                [domains addObject:file.lastPathComponent.stringByDeletingPathExtension];
            }
        }
    for (NSString *d in domains.allObjects)
        if ([d hasPrefix:@"com.apple."] || [d isEqualToString:@"com.apple"] || d.length < 3) [domains removeObject:d];

    return domains;
}

+ (NSArray<NSDictionary *> *)preferenceFilesFor:(NSArray<NSString *> *)ids {
    NSMutableDictionary<NSString *, NSMutableSet *> *owners = [NSMutableDictionary dictionary];   // domain -> package ids
    for (NSString *ident in ids)
        for (NSString *d in [self preferenceDomainsOf:ident]) {
            if (!owners[d]) owners[d] = [NSMutableSet set];
            [owners[d] addObject:ident];
        }
    NSSet *domains = [NSSet setWithArray:owners.allKeys];

    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *paths = [NSMutableSet set];
    NSMutableArray *places = [NSMutableArray arrayWithObject:@[@"real", @"/var/mobile/Library/Preferences"]];
    if ([self jbroot].length) [places insertObject:@[@"jbroot", [self jb:@"/var/mobile/Library/Preferences"]] atIndex:0];
    for (NSArray *place in places) {
        NSString *dir = place[1];
        for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
            if (![f.pathExtension isEqualToString:@"plist"] || [f hasPrefix:@"com.apple."]) continue;
            NSString *name = f.stringByDeletingPathExtension;
            NSString *match = nil;
            for (NSString *d in domains)
                if ([name isEqualToString:d] || [name hasPrefix:[d stringByAppendingString:@"."]]) { match = d; break; }
            if (!match) continue;
            NSString *path = [dir stringByAppendingPathComponent:f];
            NSString *real = path.stringByResolvingSymlinksInPath;
            if ([paths containsObject:real]) continue;
            [paths addObject:real];
            [out addObject:@{ @"domain": name, @"path": path, @"location": place[0],
                              @"packages": [owners[match].allObjects sortedArrayUsingSelector:@selector(compare:)] }];
        }
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"domain"] compare:b[@"domain"]]; }];
    return out;
}

#pragma mark Backups list

+ (NSString *)dateString:(NSDate *)date {
    return date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle] : @"Unknown date";
}
+ (NSString *)sizeString:(unsigned long long)bytes {
    return [NSByteCountFormatter stringFromByteCount:(long long)bytes countStyle:NSByteCountFormatterCountStyleFile];
}

+ (nullable NSDictionary *)manifestOfZip:(NSString *)zipPath {
    size_t len = 0;
    void *buf = rw_zip_read_entry(zipPath.fileSystemRepresentation, "manifest.json", &len);
    if (!buf) return nil;
    NSData *data = [NSData dataWithBytesNoCopy:buf length:len freeWhenDone:YES];
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? obj : nil;
}

+ (NSArray<RWBackupInfo *> *)savedBackups {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *f in [fm contentsOfDirectoryAtPath:[self backupsDir] error:nil]) {
        if (![f.pathExtension.lowercaseString isEqualToString:@"zip"]) continue;
        RWBackupInfo *b = [RWBackupInfo new];
        b.path = [[self backupsDir] stringByAppendingPathComponent:f];
        NSDictionary *attrs = [fm attributesOfItemAtPath:b.path error:nil];
        b.size = attrs.fileSize;
        b.manifest = [self manifestOfZip:b.path];
        NSNumber *unix = b.manifest[@"createdUnix"];
        b.date = [unix isKindOfClass:NSNumber.class] ? [NSDate dateWithTimeIntervalSince1970:unix.doubleValue] : (attrs.fileModificationDate ?: NSDate.distantPast);
        [out addObject:b];
    }
    [out sortUsingComparator:^NSComparisonResult(RWBackupInfo *a, RWBackupInfo *b) { return [b.date compare:a.date]; }];
    return out;
}

+ (nullable NSString *)importZip:(NSString *)path {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:[self backupsDir] withIntermediateDirectories:YES attributes:nil error:nil];
    if ([path.stringByDeletingLastPathComponent.stringByStandardizingPath isEqualToString:[self backupsDir].stringByStandardizingPath]) return @"";
    unsigned long long size = [fm attributesOfItemAtPath:path error:nil].fileSize;
    NSData *mine = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    if (!mine) return nil;
    for (RWBackupInfo *b in [self savedBackups]) {
        if (b.size != size) continue;
        NSData *other = [NSData dataWithContentsOfFile:b.path options:NSDataReadingMappedIfSafe error:nil];
        if ([other isEqualToData:mine]) return @"";
    }
    NSString *base = path.lastPathComponent.stringByDeletingPathExtension;
    if (!base.length) base = @"rewind17-Backup";
    NSString *dest = [[self backupsDir] stringByAppendingPathComponent:[base stringByAppendingPathExtension:@"zip"]];
    for (int i = 2; [fm fileExistsAtPath:dest] && i < 1000; i++)
        dest = [[self backupsDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%d.zip", base, i]];
    return [fm copyItemAtPath:path toPath:dest error:nil] ? dest : nil;
}

#pragma mark Logs

+ (NSString *)logsDir { return @"/var/mobile/Documents/rewind17/Logs"; }

+ (NSString *)startLog:(NSString *)kind {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:[self logsDir] withIntermediateDirectories:YES attributes:nil error:nil];
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy-MM-dd_HH-mm-ss";
    NSString *path = [[self logsDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.log", kind, [f stringFromDate:[NSDate date]]]];
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *head = [NSString stringWithFormat:@"Rewind17 %@ • %@ • iOS %ld.%ld.%ld • %@\n\n", RW_VERSION, kind, (long)v.majorVersion,
                      (long)v.minorVersion, (long)v.patchVersion, [self jailbreakType]];
    [head writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    gLogPath = path;
    gLogPaused = NO;
    // keep the 30 newest
    NSArray *all = [self savedLogs];
    for (NSUInteger i = 30; i < all.count; i++) [fm removeItemAtPath:all[i] error:nil];
    return path;
}

+ (RWLog)loggerWritingTo:(NSString *)path ui:(RWLog)ui {
    return ^(NSString *line) {
        RWAppendToLog(line);
        if (ui) ui(line);
    };
}

+ (NSArray<NSString *> *)savedLogs {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *f in [fm contentsOfDirectoryAtPath:[self logsDir] error:nil])
        if ([f hasSuffix:@".log"]) [out addObject:[[self logsDir] stringByAppendingPathComponent:f]];
    [out sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDate *da = [fm attributesOfItemAtPath:a error:nil].fileModificationDate ?: NSDate.distantPast;
        NSDate *db = [fm attributesOfItemAtPath:b error:nil].fileModificationDate ?: NSDate.distantPast;
        return [db compare:da];
    }];
    return out;
}

#pragma mark Helper

+ (int)runHelper:(NSArray<NSString *> *)args log:(nullable RWLog)log {
    NSString *path = [self helperPath];
    if (![NSFileManager.defaultManager isExecutableFileAtPath:path]) {
        if (log) log([NSString stringWithFormat:@"Helper not found at %@. Reinstall Rewind17.", path]);
        return -1;
    }
    NSMutableArray *all = [NSMutableArray arrayWithObject:path];
    [all addObjectsFromArray:args];
    char **argv = calloc(all.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < all.count; i++) argv[i] = strdup([all[i] fileSystemRepresentation]);

    int fds[2];
    if (pipe(fds) != 0) { for (NSUInteger i = 0; i < all.count; i++) free(argv[i]); free(argv); return -1; }
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    posix_spawn_file_actions_addclose(&fa, fds[1]);
    // own session, so it isn't tied to the app's terminal session if the app is closed
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);
    pid_t pid = 0;
    int err = posix_spawn(&pid, argv[0], &fa, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    for (NSUInteger i = 0; i < all.count; i++) free(argv[i]);
    free(argv);
    if (err != 0) {
        close(fds[0]);
        if (log) log([NSString stringWithFormat:@"Couldn't start the helper (%s).", strerror(err)]);
        return -1;
    }
    NSMutableData *pending = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(fds[0], buf, sizeof(buf))) > 0) {
        [pending appendBytes:buf length:(NSUInteger)n];
        while (YES) {
            const char *bytes = pending.bytes;
            const char *nl = memchr(bytes, '\n', pending.length);
            if (!nl) break;
            NSUInteger len = (NSUInteger)(nl - bytes);
            NSString *line = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
            [pending replaceBytesInRange:NSMakeRange(0, len + 1) withBytes:NULL length:0];
            if (log && line.length) log(line);
        }
    }
    if (pending.length && log) log([[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding] ?: @"");
    close(fds[0]);
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

static NSString *RWStamp(NSDate *date);

+ (nullable NSString *)scheduleUserspaceRebootIn:(int)seconds {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [[self workDir] stringByAppendingPathComponent:[@"reboot-" stringByAppendingString:RWStamp([NSDate date])]];
    [fm removeItemAtPath:dir error:nil];
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) return nil;
    // .running keeps cleanWorkDir away from it
    [@"" writeToFile:[dir stringByAppendingPathComponent:@".running"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    if (![fm isExecutableFileAtPath:[self helperPath]]) return nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self runHelper:@[@"reboot-in", @(seconds).stringValue, dir] log:nil];
    });
    return dir;
}
+ (void)cancelScheduledReboot:(NSString *)token {
    [@"" writeToFile:[token stringByAppendingPathComponent:@"cancel"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
}
+ (void)rebootScheduledNow:(NSString *)token {
    [@"" writeToFile:[token stringByAppendingPathComponent:@"now"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
}
+ (void)userspaceRebootWithCompletion:(void (^)(int code))failed {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int code = [self runHelper:@[@"reboot"] log:nil];
        // still alive: the reboot didn't happen
        dispatch_async(dispatch_get_main_queue(), ^{ failed(code); });
    });
}

#pragma mark Backup

static NSString *RWStamp(NSDate *date) {
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyy-MM-dd_HH-mm-ss";
    return [f stringFromDate:date];
}

static NSString *RWDeviceModel(void) {
    char buf[64] = "";
    size_t len = sizeof(buf);
    sysctlbyname("hw.machine", buf, &len, NULL, 0);
    return @(buf);
}

// Control file for a repack: the status paragraph without the fields dpkg adds on install.
static NSString *RWControlFrom(RWPackage *p) {
    NSSet *drop = [NSSet setWithArray:@[@"status", @"config-version", @"conffiles"]];
    NSMutableArray *lines = [NSMutableArray array];
    BOOL skipping = NO;
    for (NSString *line in [p.paragraph componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        unichar c = [line characterAtIndex:0];
        if (c == ' ' || c == '\t') { if (!skipping) [lines addObject:line]; continue; }
        NSRange r = [line rangeOfString:@":"];
        NSString *key = r.location == NSNotFound ? @"" : [line substringToIndex:r.location].lowercaseString;
        skipping = [drop containsObject:key];
        if (!skipping) [lines addObject:line];
    }
    return [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
}

// Every .deb lying around in cache / download folders (apt, Sileo, DebHoarder and similar).
+ (NSArray<NSString *> *)debIndex {
    NSArray *dirs = @[[self jb:@"/var/cache/apt/archives"],
                      [self jb:@"/var/mobile/Library/Caches/org.coolstar.SileoStore"],
                      @"/var/mobile/Library/Caches/org.coolstar.SileoStore",
                      [self jb:@"/var/mobile/Library/Application Support/Sileo"],
                      [self jb:@"/var/mobile/Documents"],
                      @"/var/mobile/Documents"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *dir in dirs) {
        NSDirectoryEnumerator *e = [fm enumeratorAtPath:dir];
        NSString *rel;
        while ((rel = [e nextObject])) {
            if ([rel caseInsensitiveCompare:@"rewind17"] == NSOrderedSame || e.level > 4) { [e skipDescendants]; continue; }
            if (![rel.pathExtension.lowercaseString isEqualToString:@"deb"]) continue;
            NSString *full = [dir stringByAppendingPathComponent:rel];
            NSString *real = full.stringByResolvingSymlinksInPath;
            if ([seen containsObject:real]) continue;
            [seen addObject:real];
            [out addObject:full];
        }
    }
    return out;
}

+ (nullable NSString *)cachedDebFor:(RWPackage *)p index:(NSArray<NSString *> *)index {
    NSString *encoded = [p.version stringByReplacingOccurrencesOfString:@":" withString:@"%3a"];
    NSArray *prefixes = @[[NSString stringWithFormat:@"%@_%@_", p.identifier, encoded],
                          [NSString stringWithFormat:@"%@_%@_", p.identifier, p.version],
                          [NSString stringWithFormat:@"%@_%@.deb", p.identifier, p.version]];
    for (NSString *path in index) {
        NSString *name = path.lastPathComponent;
        for (NSString *pre in prefixes) if ([name hasPrefix:pre]) return path;
    }
    return nil;
}

+ (nullable NSString *)backupPackages:(NSArray<NSString *> *)selected dependencies:(NSArray<NSString *> *)deps
                           includeDebs:(BOOL)includeDebs includePrefs:(BOOL)includePrefs includeSources:(BOOL)includeSources
                                   log:(RWLog)log error:(NSString **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDate *now = [NSDate date];
    NSString *stamp = RWStamp(now);
    NSString *work = [[self workDir] stringByAppendingPathComponent:[@"backup-" stringByAppendingString:stamp]];
    NSString *debsDir = [work stringByAppendingPathComponent:@"debs"];
    [fm removeItemAtPath:work error:nil];
    if (![fm createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil]) {
        if (error) *error = @"Couldn't create the work folder in Documents/rewind17.";
        return nil;
    }
    NSDictionary<NSString *, RWPackage *> *installed = [self installedPackages];
    NSMutableArray *ids = [selected mutableCopy];
    for (NSString *d in deps) if (![ids containsObject:d]) [ids addObject:d];

    // 1. packages
    log([NSString stringWithFormat:@"Backing up %lu package(s)…", (unsigned long)ids.count]);
    NSMutableArray *entries = [NSMutableArray array];
    NSString *infoDir = [self jb:@"/var/lib/dpkg/info"];
    int cached = 0, repacked = 0, failed = 0, incomplete = 0;
    NSArray *debIndex = includeDebs ? [self debIndex] : @[];
    if (includeDebs) {
        [fm createDirectoryAtPath:debsDir withIntermediateDirectories:YES attributes:nil error:nil];
        log([NSString stringWithFormat:@"Found %lu .deb file(s) in cache and download folders.", (unsigned long)debIndex.count]);
    }
    for (NSString *ident in ids) {
        RWPackage *p = installed[ident];
        if (!p) { log([NSString stringWithFormat:@"• %@ is no longer installed, skipped", ident]); continue; }
        NSMutableArray *flatDeps = [NSMutableArray array];
        for (NSArray *g in p.dependencyGroups) [flatDeps addObject:[g componentsJoinedByString:@" | "]];
        NSMutableDictionary *entry = [@{ @"id": ident, @"name": p.name, @"version": p.version,
                                         @"architecture": p.architecture, @"section": p.section,
                                         @"selected": @([selected containsObject:ident]), @"depends": flatDeps } mutableCopy];
        for (NSString *field in @[@"Provides", @"Conflicts", @"Replaces", @"Breaks"]) {
            NSString *v = p.fields[field];
            if (v.length) entry[field.lowercaseString] = v;
        }
        if (includeDebs && !RWNeverBackUp(p)) {
            NSString *dest = [debsDir stringByAppendingPathComponent:[ident stringByAppendingPathExtension:@"deb"]];
            NSString *cache = [self cachedDebFor:p index:debIndex];
            if (cache && [fm copyItemAtPath:cache toPath:dest error:nil]) {
                entry[@"deb"] = [@"debs/" stringByAppendingString:dest.lastPathComponent];
                entry[@"debSource"] = @"cache";
                cached++;
                log([NSString stringWithFormat:@"• %@ %@: original .deb from cache", p.name, p.version]);
            } else {
                NSString *ctrl = [debsDir stringByAppendingPathComponent:[@".ctrl-" stringByAppendingString:ident]];
                [fm createDirectoryAtPath:ctrl withIntermediateDirectories:YES attributes:nil error:nil];
                [RWControlFrom(p) writeToFile:[ctrl stringByAppendingPathComponent:@"control"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
                for (NSString *ext in @[@"preinst", @"postinst", @"prerm", @"postrm", @"triggers", @"shlibs", @"conffiles", @"extrainst_"]) {
                    NSString *src = [infoDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", ident, ext]];
                    if ([fm fileExistsAtPath:src]) [fm copyItemAtPath:src toPath:[ctrl stringByAppendingPathComponent:ext] error:nil];
                }
                NSMutableArray *out = [NSMutableArray array];
                int rc = [self runHelper:@[@"repack", ident, debsDir] log:^(NSString *line) { [out addObject:line]; }];
                [fm removeItemAtPath:ctrl error:nil];
                int missingFiles = 0;
                NSMutableArray *details = [NSMutableArray array];
                for (NSString *l in out) {
                    if ([l hasPrefix:@"INCOMPLETE "]) { missingFiles = [[l substringFromIndex:11] intValue]; continue; }
                    if ([l hasPrefix:@"dpkg-deb: building package"]) continue;
                    [details addObject:l];
                }
                if (rc == 0 && [fm fileExistsAtPath:dest]) {
                    entry[@"deb"] = [@"debs/" stringByAppendingString:dest.lastPathComponent];
                    entry[@"debSource"] = @"repack";
                    if (missingFiles) { entry[@"debMissingFiles"] = @(missingFiles); incomplete++; }
                    repacked++;
                    log(missingFiles ? [NSString stringWithFormat:@"• %@ %@: rebuilt .deb, INCOMPLETE (%d files missing)", p.name, p.version, missingFiles]
                                     : [NSString stringWithFormat:@"• %@ %@: rebuilt .deb", p.name, p.version]);
                    for (NSString *l in details) log([@"    " stringByAppendingString:l]);
                } else {
                    failed++;
                    log([NSString stringWithFormat:@"• %@ %@: couldn't rebuild the .deb (%d), it will be reinstalled from your sources", p.name, p.version, rc]);
                    for (NSString *l in details) log([@"    " stringByAppendingString:l]);
                }
            }
        } else {
            log([NSString stringWithFormat:@"• %@ %@%@", p.name, p.version, RWNeverBackUp(p) ? @" (comes with Dopamine, name only)" : @""]);
        }
        [entries addObject:entry];
    }
    if (includeDebs) log([NSString stringWithFormat:@"Debs: %d from cache, %d rebuilt (%d incomplete), %d without a deb.", cached, repacked, incomplete, failed]);

    // Check that everything these packages depend on is either in the backup or a system package every jailbreak has.
    {
        NSMutableSet *covered = [NSMutableSet set];
        for (NSDictionary *e in entries) if (!includeDebs || e[@"deb"]) [covered addObject:e[@"id"]];
        for (RWPackage *q in installed.allValues) {
            if (!RWNeverBackUp(q)) continue;
            [covered addObject:q.identifier];
            for (NSString *prov in [q.fields[@"Provides"] componentsSeparatedByString:@","]) {
                NSString *n = [[prov componentsSeparatedByString:@"("].firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
                if (n.length) [covered addObject:n];
            }
        }
        // names provided by packages in the backup count too
        for (NSDictionary *e in entries) {
            RWPackage *q = installed[e[@"id"]];
            if (!q || (includeDebs && !e[@"deb"])) continue;
            for (NSString *prov in [q.fields[@"Provides"] componentsSeparatedByString:@","]) {
                NSString *n = [[prov componentsSeparatedByString:@"("].firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
                if (n.length) [covered addObject:n];
            }
        }
        NSMutableArray *gaps = [NSMutableArray array];
        for (NSDictionary *e in entries) {
            RWPackage *q = installed[e[@"id"]];
            for (NSArray *alts in q.dependencyGroups) {
                BOOL ok = NO;
                for (NSString *a in alts) if ([covered containsObject:a]) { ok = YES; break; }
                if (!ok) [gaps addObject:[NSString stringWithFormat:@"%@ (needed by %@)", [alts componentsJoinedByString:@" | "], q.name]];
            }
        }
        if (gaps.count)
            log([NSString stringWithFormat:@"Not in this backup, so a restore will need your sources for: %@", [gaps componentsJoinedByString:@"; "]]);
        else
            log(includeDebs ? @"Every dependency is in this backup (apart from what a fresh Dopamine comes with): a restore needs no sources."
                            : @"Every dependency is listed (without .deb files a restore downloads them from your sources).");
    }

    // 2. preferences
    NSMutableArray *prefEntries = [NSMutableArray array];
    if (includePrefs) {
        NSArray *prefs = [self preferenceFilesFor:ids];
        for (NSDictionary *pf in prefs) {
            NSString *relDir = [@"prefs" stringByAppendingPathComponent:pf[@"location"]];
            NSString *dir = [work stringByAppendingPathComponent:relDir];
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *name = [pf[@"path"] lastPathComponent];
            NSData *data = [NSData dataWithContentsOfFile:pf[@"path"]];
            if (data && [data writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES]) {
                [prefEntries addObject:@{ @"domain": pf[@"domain"], @"location": pf[@"location"],
                                          @"file": [relDir stringByAppendingPathComponent:name],
                                          @"packages": pf[@"packages"] ?: @[] }];
            } else {
                log([NSString stringWithFormat:@"Couldn't read %@", pf[@"path"]]);
            }
        }
        log([NSString stringWithFormat:@"Preferences: %lu file(s).", (unsigned long)prefEntries.count]);
    }

    // 3. sources
    NSMutableArray *sourceEntries = [NSMutableArray array];
    if (includeSources) {
        NSString *dir = [work stringByAppendingPathComponent:@"sources"];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *src = [self jb:@"/etc/apt/sources.list.d"];
        for (NSString *f in [fm contentsOfDirectoryAtPath:src error:nil]) {
            if (!([f hasSuffix:@".sources"] || [f hasSuffix:@".list"])) continue;
            if ([fm copyItemAtPath:[src stringByAppendingPathComponent:f] toPath:[dir stringByAppendingPathComponent:f] error:nil])
                [sourceEntries addObject:[@"sources/" stringByAppendingString:f]];
        }
        NSString *main = [self jb:@"/etc/apt/sources.list"];
        NSString *mainText = [NSString stringWithContentsOfFile:main encoding:NSUTF8StringEncoding error:nil];
        if ([mainText rangeOfString:@"deb "].location != NSNotFound &&
            [fm copyItemAtPath:main toPath:[dir stringByAppendingPathComponent:@"sources.list"] error:nil])
            [sourceEntries addObject:@"sources/sources.list"];
        log([NSString stringWithFormat:@"Sources: %lu file(s).", (unsigned long)sourceEntries.count]);
    }

    // 4. manifest
    NSISO8601DateFormatter *iso = [NSISO8601DateFormatter new];
    iso.timeZone = NSTimeZone.localTimeZone;
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    NSDictionary *manifest = @{
        @"format": @1, @"app": @"Rewind17", @"appVersion": RW_VERSION,
        @"created": [iso stringFromDate:now], @"createdUnix": @((long long)now.timeIntervalSince1970),
        @"device": RWDeviceModel(),
        @"iOS": [NSString stringWithFormat:@"%ld.%ld.%ld", (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion],
        @"jailbreak": [self jailbreakType], @"packageArchitecture": [self packageArchitecture],
        @"packages": entries, @"prefs": prefEntries, @"sources": sourceEntries,
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    [json writeToFile:[work stringByAppendingPathComponent:@"manifest.json"] atomically:YES];

    // 5. zip
    log(@"Writing the zip…");
    [fm createDirectoryAtPath:[self backupsDir] withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *zip = [[self backupsDir] stringByAppendingPathComponent:[NSString stringWithFormat:@"rewind17-%@.zip", stamp]];
    char err[512] = "";
    int rc = rw_zip_dir(work.fileSystemRepresentation, zip.fileSystemRepresentation, err, sizeof(err));
    [fm removeItemAtPath:work error:nil];
    if (rc != 0) {
        if (error) *error = [NSString stringWithFormat:@"Couldn't write the zip: %s", err];
        return nil;
    }
    log([NSString stringWithFormat:@"Saved %@ (%@).", zip.lastPathComponent, [self sizeString:[fm attributesOfItemAtPath:zip error:nil].fileSize]]);
    return zip;
}

#pragma mark Restore

+ (void)cleanWorkDir {
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *f in [fm contentsOfDirectoryAtPath:[self workDir] error:nil]) {
        NSString *dir = [[self workDir] stringByAppendingPathComponent:f];
        // an install may still be running after the app was closed: keep its folder for 2 hours
        NSDate *mark = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:@".running"] error:nil].fileModificationDate;
        if (mark && -mark.timeIntervalSinceNow < 2 * 3600) continue;
        [fm removeItemAtPath:dir error:nil];
    }
}

+ (nullable NSString *)unpackZip:(NSString *)zipPath error:(NSString **)error {
    NSString *dir = [[self workDir] stringByAppendingPathComponent:[@"restore-" stringByAppendingString:RWStamp([NSDate date])]];
    [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
    char err[512] = "";
    if (rw_unzip(zipPath.fileSystemRepresentation, dir.fileSystemRepresentation, err, sizeof(err)) != 0) {
        if (error) *error = @(err);
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        return nil;
    }
    if (![NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:@"manifest.json"]]) {
        if (error) *error = @"This zip has no manifest.json, so it isn't a Rewind17 backup.";
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        return nil;
    }
    return dir;
}

static NSString *RWNormURI(NSString *uri) {
    NSString *u = uri.lowercaseString;
    for (NSString *scheme in @[@"https://", @"http://"]) if ([u hasPrefix:scheme]) u = [u substringFromIndex:scheme.length];
    while ([u hasSuffix:@"/"]) u = [u substringToIndex:u.length - 1];
    return u;
}

static NSArray<NSString *> *RWURIsInStanza(NSString *stanza) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in [stanza componentsSeparatedByString:@"\n"]) {
        if (![line.lowercaseString hasPrefix:@"uris:"]) continue;
        for (NSString *u in [[line substringFromIndex:5] componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
            if (u.length) [out addObject:RWNormURI(u)];
    }
    return out;
}

static NSString *RWURIInListLine(NSString *line) {
    NSString *t = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!([t hasPrefix:@"deb "] || [t hasPrefix:@"deb-src "])) return nil;
    NSArray *tokens = [t componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    BOOL inOptions = NO;
    for (NSUInteger i = 1; i < tokens.count; i++) {
        NSString *tok = tokens[i];
        if (!tok.length) continue;
        if ([tok hasPrefix:@"["]) inOptions = YES;
        if (inOptions) { if ([tok hasSuffix:@"]"]) inOptions = NO; continue; }
        return RWNormURI(tok);
    }
    return nil;
}

static void RWAddURIsOfFile(NSString *path, NSMutableSet *set) {
    NSString *text = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    if (!text) return;
    if ([path hasSuffix:@".sources"]) [set addObjectsFromArray:RWURIsInStanza(text)];
    else for (NSString *line in [text componentsSeparatedByString:@"\n"]) { NSString *u = RWURIInListLine(line); if (u) [set addObject:u]; }
}

// Writes merged source files into outDir. Returns how many files were written.
+ (int)mergeSourcesFrom:(NSString *)srcDir into:(NSString *)outDir log:(RWLog)log {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *live = [self jb:@"/etc/apt/sources.list.d"];
    NSMutableSet *existing = [NSMutableSet set];
    for (NSString *f in [fm contentsOfDirectoryAtPath:live error:nil]) RWAddURIsOfFile([live stringByAppendingPathComponent:f], existing);
    RWAddURIsOfFile([self jb:@"/etc/apt/sources.list"], existing);
    [fm createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:nil];
    int written = 0;
    for (NSString *f in [fm contentsOfDirectoryAtPath:srcDir error:nil]) {
        BOOL isSources = [f hasSuffix:@".sources"];
        if (!isSources && ![f hasSuffix:@".list"]) continue;
        NSString *text = [[NSString stringWithContentsOfFile:[srcDir stringByAppendingPathComponent:f] encoding:NSUTF8StringEncoding error:nil]
                          stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        if (!text) continue;
        NSMutableArray *kept = [NSMutableArray array];
        if (isSources) {
            for (NSString *stanza in [text componentsSeparatedByString:@"\n\n"]) {
                NSString *s = [stanza stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                NSArray *uris = RWURIsInStanza(s);
                if (!uris.count) continue;
                BOOL allThere = YES;
                for (NSString *u in uris) if (![existing containsObject:u]) allThere = NO;
                if (allThere) continue;
                [existing addObjectsFromArray:uris];
                [kept addObject:s];
            }
        } else {
            for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
                NSString *u = RWURIInListLine(line);
                if (!u || [existing containsObject:u]) continue;
                [existing addObject:u];
                [kept addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
            }
        }
        if (!kept.count) { log([NSString stringWithFormat:@"• %@: every source is already added", f]); continue; }
        NSString *outName = [f isEqualToString:@"sources.list"] ? @"rewind17-restored.list" : f;
        NSString *current = [[NSString stringWithContentsOfFile:[live stringByAppendingPathComponent:outName] encoding:NSUTF8StringEncoding error:nil]
                             stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        NSString *joined = [kept componentsJoinedByString:isSources ? @"\n\n" : @"\n"];
        NSString *merged = current.length ? [NSString stringWithFormat:@"%@%@%@\n", current, isSources ? @"\n\n" : @"\n", joined]
                                          : [joined stringByAppendingString:@"\n"];
        if ([merged writeToFile:[outDir stringByAppendingPathComponent:outName] atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            written++;
            log([NSString stringWithFormat:@"• %@: adding %lu source(s)", outName, (unsigned long)kept.count]);
        }
    }
    return written;
}

// Names in a Provides/Conflicts field, without versions.
static NSSet<NSString *> *RWNames(NSString *field) {
    NSMutableSet *out = [NSMutableSet set];
    for (NSString *part in [field componentsSeparatedByString:@","]) {
        NSString *n = [[part componentsSeparatedByString:@"("].firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
        n = [n componentsSeparatedByString:@":"].firstObject;
        if (n.length) [out addObject:n];
    }
    return out;
}

// What the backup's packages provide: provided name -> package id (Provides from the manifest,
// plus the tweak loaders' "mobilesubstrate" for backups made before 1.2.3).
static NSDictionary<NSString *, NSString *> *RWBackupProviders(NSDictionary *manifest, NSArray<NSString *> *ids) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSSet *loaders = [NSSet setWithArray:@[@"ellekit", @"org.coolstar.libhooker", @"com.ex.substitute", @"science.xnu.substitute"]];
    for (NSDictionary *e in manifest[@"packages"]) {
        if (![e isKindOfClass:NSDictionary.class] || ![ids containsObject:e[@"id"]]) continue;
        for (NSString *n in RWNames([e[@"provides"] isKindOfClass:NSString.class] ? e[@"provides"] : @"")) if (!out[n]) out[n] = e[@"id"];
        if ([loaders containsObject:e[@"id"]] && !out[@"mobilesubstrate"]) out[@"mobilesubstrate"] = e[@"id"];
    }
    return out;
}

// If an installed package already does what this backup package does (the tweak loader, or anything
// providing the same thing), returns that package's name: restoring would make apt replace it.
+ (nullable NSString *)installedPackageCovering:(NSDictionary *)entry installed:(NSDictionary<NSString *, RWPackage *> *)installed {
    static NSSet *loaders;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        loaders = [NSSet setWithArray:@[@"ellekit", @"org.coolstar.libhooker", @"com.ex.substitute", @"mobilesubstrate",
                                        @"com.saurik.substrate", @"science.xnu.substitute"]];
    });
    NSString *ident = entry[@"id"];
    if ([loaders containsObject:ident])
        for (NSString *l in loaders) if (![l isEqualToString:ident] && installed[l]) return l;

    NSMutableSet *mine = [RWNames([entry[@"provides"] isKindOfClass:NSString.class] ? entry[@"provides"] : @"") mutableCopy];
    NSSet *conflicts = RWNames([entry[@"conflicts"] isKindOfClass:NSString.class] ? entry[@"conflicts"] : @"");
    for (RWPackage *p in installed.allValues) {
        if ([p.identifier isEqualToString:ident]) continue;
        if ([conflicts containsObject:p.identifier]) return p.identifier;
        if (mine.count && [RWNames(p.fields[@"Provides"] ?: @"") intersectsSet:mine]) return p.identifier;
    }
    return nil;
}

// Writes every key of a backed-up plist into a preferences domain of the mobile user through cfprefsd,
// then checks that the values arrived. Returns NO (so the file is copied instead) if anything is off.
+ (BOOL)setPreferences:(NSDictionary *)values domain:(NSString *)domain {
    if (![values isKindOfClass:NSDictionary.class] || !domain.length) return NO;
    CFStringRef d = (__bridge CFStringRef)domain;
    if (values.count) CFPreferencesSetMultiple((__bridge CFDictionaryRef)values, NULL, d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!CFPreferencesSynchronize(d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)) return NO;
    for (NSString *key in values) {
        id now = CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)key, d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
        if (![now isEqual:values[key]]) return NO;
    }
    return YES;
}

// Install lines sorted so every package comes after the packages it depends on (as recorded in the backup).
+ (NSArray<NSString *> *)dependencyOrder:(NSArray<NSString *> *)lines ids:(NSArray<NSString *> *)ids manifest:(NSDictionary *)manifest {
    NSMutableDictionary<NSString *, NSArray *> *deps = [NSMutableDictionary dictionary];
    for (NSDictionary *e in manifest[@"packages"]) {
        if (![e isKindOfClass:NSDictionary.class] || ![e[@"id"] isKindOfClass:NSString.class]) continue;
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *group in e[@"depends"]) {
            if (![group isKindOfClass:NSString.class]) continue;
            for (NSString *alt in [group componentsSeparatedByString:@"|"])
                [names addObject:[alt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]];
        }
        deps[e[@"id"]] = names;
    }
    NSMutableDictionary *lineOf = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < ids.count && i < lines.count; i++) lineOf[ids[i]] = lines[i];
    // a dependency on something provided (mobilesubstrate) means: install its provider (ElleKit) first
    NSDictionary *providers = RWBackupProviders(manifest, ids);
    for (NSString *ident in deps.allKeys) {
        NSMutableArray *mapped = [NSMutableArray array];
        for (NSString *d in deps[ident]) [mapped addObject:(lineOf[d] || !providers[d]) ? d : providers[d]];
        deps[ident] = mapped;
    }
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *done = [NSMutableSet set], *visiting = [NSMutableSet set];
    __block void (^visit)(NSString *);
    __weak __block void (^weakVisit)(NSString *);
    visit = ^(NSString *ident) {
        if ([done containsObject:ident] || [visiting containsObject:ident] || !lineOf[ident]) return;
        [visiting addObject:ident];
        for (NSString *d in deps[ident]) weakVisit(d);
        [visiting removeObject:ident];
        [done addObject:ident];
        [out addObject:lineOf[ident]];
    };
    weakVisit = visit;
    for (NSString *ident in ids) visit(ident);
    return out;
}

// Can this backup's .deb files be installed on this jailbreak? Old backups without a type count as roothide.
+ (NSArray<NSDictionary *> *)prefsIn:(NSDictionary *)manifest forPackages:(NSSet<NSString *> *)ids {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *pf in manifest[@"prefs"]) {
        if (![pf isKindOfClass:NSDictionary.class]) continue;
        NSArray *owners = pf[@"packages"];
        BOOL hit = NO;
        if ([owners isKindOfClass:NSArray.class] && owners.count) {
            for (NSString *o in owners) if ([ids containsObject:o]) { hit = YES; break; }
        } else {
            // backups made before 1.3.6 don't say whose file it is: match the domain to the package id
            NSString *dom = pf[@"domain"];
            for (NSString *i in ids)
                if ([dom isEqualToString:i] || [dom hasPrefix:[i stringByAppendingString:@"."]] || [i hasPrefix:[dom stringByAppendingString:@"."]]) { hit = YES; break; }
        }
        if (hit) [out addObject:pf];
    }
    return out;
}

+ (BOOL)debsFitThisJailbreak:(NSDictionary *)manifest {
    NSString *type = [manifest[@"jailbreak"] isKindOfClass:NSString.class] ? manifest[@"jailbreak"] : @"roothide";
    if ([type isEqualToString:@"unknown"]) type = @"roothide";
    return [type isEqualToString:[self jailbreakType]];
}

+ (BOOL)restoreFromFolder:(NSString *)folder manifest:(NSDictionary *)manifest packages:(nullable NSArray<NSString *> *)packageIds
                    prefs:(BOOL)prefs sources:(BOOL)sources log:(RWLog)log error:(NSString **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *problems = [NSMutableArray array];

    // 1. sources first, so apt can download what has no .deb
    if (sources && [manifest[@"sources"] count]) {
        log(@"— Sources —");
        NSString *out = [folder stringByAppendingPathComponent:@"sources-out"];
        int n = [self mergeSourcesFrom:[folder stringByAppendingPathComponent:@"sources"] into:out log:log];
        if (n > 0) {
            int rc = [self runHelper:@[@"sources", out] log:log];
            if (rc != 0) [problems addObject:[NSString stringWithFormat:@"sources (%d)", rc]];
        }
    }

    // 2. packages
    if (packageIds.count) {
        log(@"— Packages —");
        NSDictionary *installed = [self installedPackages];
        BOOL sameJailbreak = [self debsFitThisJailbreak:manifest];
        if (!sameJailbreak)
            log([NSString stringWithFormat:@"This backup was made on a %@ jailbreak and this one is %@: its .deb files don't fit here, so every package comes from your sources.",
                 manifest[@"jailbreak"], [self jailbreakType]]);
        NSMutableArray *lines = [NSMutableArray array], *lineIds = [NSMutableArray array];
        for (NSDictionary *entry in manifest[@"packages"]) {
            NSString *ident = entry[@"id"];
            if (![ident isKindOfClass:NSString.class] || ![packageIds containsObject:ident]) continue;
            RWPackage *have = installed[ident];
            if (have) { log([NSString stringWithFormat:@"• %@: already installed (%@)", entry[@"name"] ?: ident, have.version]); continue; }
            NSString *taken = [self installedPackageCovering:entry installed:installed];
            if (taken) {
                log([NSString stringWithFormat:@"• %@: skipped, this jailbreak already has %@ for that job (installing it would replace it)", entry[@"name"] ?: ident, taken]);
                continue;
            }
            NSString *deb = sameJailbreak ? entry[@"deb"] : nil;
            NSString *debPath = [deb isKindOfClass:NSString.class] ? [folder stringByAppendingPathComponent:deb] : nil;
            [lineIds addObject:ident];
            if (debPath && [fm fileExistsAtPath:debPath]) {
                [lines addObject:debPath];
                log([NSString stringWithFormat:@"• %@ %@: from the backup's .deb", entry[@"name"] ?: ident, entry[@"version"] ?: @""]);
            } else {
                [lines addObject:ident];
                log([NSString stringWithFormat:@"• %@: from your sources", entry[@"name"] ?: ident]);
            }
        }
        // Dependencies that are neither installed here nor in the backup (e.g. jailbreak packages such as
        // com.roothide.patchloader that a fresh jailbreak doesn't have yet) come from your sources.
        if (lines.count) {
            NSMutableSet *have = [NSMutableSet setWithArray:lineIds];
            [have addObjectsFromArray:RWBackupProviders(manifest, lineIds).allKeys];   // e.g. mobilesubstrate <- ellekit
            for (RWPackage *p in installed.allValues) {
                [have addObject:p.identifier];
                for (NSString *prov in [p.fields[@"Provides"] componentsSeparatedByString:@","]) {
                    NSString *n = prov;
                    NSRange r = [n rangeOfString:@"("];
                    if (r.location != NSNotFound) n = [n substringToIndex:r.location];
                    n = [n stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
                    if (n.length) [have addObject:n];
                }
            }
            NSCharacterSet *badChars = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789.+-"] invertedSet];
            NSMutableArray *extra = [NSMutableArray array];
            for (NSDictionary *entry in manifest[@"packages"]) {
                if (![entry isKindOfClass:NSDictionary.class] || ![lineIds containsObject:entry[@"id"]]) continue;
                for (NSString *group in entry[@"depends"]) {
                    if (![group isKindOfClass:NSString.class]) continue;
                    NSMutableArray *alts = [NSMutableArray array];
                    BOOL ok = NO;
                    for (NSString *a in [group componentsSeparatedByString:@"|"]) {
                        NSString *n = [a stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
                        if (!n.length) continue;
                        [alts addObject:n];
                        if ([have containsObject:n]) ok = YES;
                    }
                    if (ok || !alts.count) continue;
                    NSString *want = alts.firstObject;
                    if ([want rangeOfCharacterFromSet:badChars].location != NSNotFound) continue;
                    [have addObject:want];
                    [extra addObject:want];
                    log([NSString stringWithFormat:@"• %@: needed by %@, not installed and not in the backup, so it comes from your sources", want, entry[@"name"] ?: entry[@"id"]]);
                }
            }
            for (NSString *x in extra) { [lines insertObject:x atIndex:0]; [lineIds insertObject:x atIndex:0]; }
        }
        if (lines.count) {
            NSArray *ordered = [self dependencyOrder:lines ids:lineIds manifest:manifest];
            [[[ordered componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] writeToFile:[folder stringByAppendingPathComponent:@"install.txt"]
                                                                                     atomically:YES encoding:NSUTF8StringEncoding error:nil];
            __block NSString *notInstalled = nil;
            NSArray *args = gLogPath ? @[@"install", folder, gLogPath] : @[@"install", folder];
            gLogPaused = gLogPath != nil;          // the helper copies its output into the log file
            int rc = [self runHelper:args log:^(NSString *line) {
                if ([line hasPrefix:@"Not installed ("]) notInstalled = line;
                log(line);
            }];
            gLogPaused = NO;
            if (rc != 0) [problems addObject:notInstalled ?: [NSString stringWithFormat:@"package install (%d)", rc]];
        } else {
            log(@"Nothing to install.");
        }
    }

    // 3. preferences
    //    Normal Preferences folder: handed to cfprefsd through the preferences API, so it takes them
    //    in while running (force-quitting cfprefsd can make SpringBoard respring).
    //    Jailbreak Preferences folder: plain file copy.
    if (prefs && [manifest[@"prefs"] count]) {
        log(@"— Preferences —");
        // only the files on the manifest's list (the restore screen narrows it to the checked packages);
        // the unpacked folder is a temporary copy, so the others are simply removed from it
        NSMutableSet *allowed = [NSMutableSet set];
        for (NSDictionary *pf in manifest[@"prefs"])
            if ([pf isKindOfClass:NSDictionary.class] && [pf[@"file"] isKindOfClass:NSString.class]) [allowed addObject:pf[@"file"]];
        for (NSString *loc in @[@"jbroot", @"real"]) {
            NSString *rel = [@"prefs" stringByAppendingPathComponent:loc];
            for (NSString *f in [fm contentsOfDirectoryAtPath:[folder stringByAppendingPathComponent:rel] error:nil])
                if (![allowed containsObject:[rel stringByAppendingPathComponent:f]])
                    [fm removeItemAtPath:[[folder stringByAppendingPathComponent:rel] stringByAppendingPathComponent:f] error:nil];
        }
        NSString *jbDir = [[folder stringByAppendingPathComponent:@"prefs"] stringByAppendingPathComponent:@"jbroot"];
        if ([self jbroot].length && [fm contentsOfDirectoryAtPath:jbDir error:nil].count) {
            int rc = [self runHelper:@[@"prefs", jbDir, @"jbroot"] log:log];
            if (rc != 0) [problems addObject:[NSString stringWithFormat:@"preferences (%d)", rc]];
        }
        NSString *realDir = [[folder stringByAppendingPathComponent:@"prefs"] stringByAppendingPathComponent:@"real"];
        NSString *fallbackDir = [[folder stringByAppendingPathComponent:@"prefs"] stringByAppendingPathComponent:@"real-files"];
        int viaCf = 0, viaFile = 0;
        for (NSString *f in [fm contentsOfDirectoryAtPath:realDir error:nil]) {
            if (![f hasSuffix:@".plist"] || [f hasPrefix:@"com.apple."]) continue;
            NSString *domain = f.stringByDeletingPathExtension;
            NSString *src = [realDir stringByAppendingPathComponent:f];
            NSDictionary *values = [NSDictionary dictionaryWithContentsOfFile:src];
            if ([self setPreferences:values domain:domain]) {
                viaCf++;
                log([NSString stringWithFormat:@"restored %@ (through cfprefsd)", f]);
            } else {
                // couldn't go through cfprefsd: copy the file instead
                [fm createDirectoryAtPath:fallbackDir withIntermediateDirectories:YES attributes:nil error:nil];
                [fm copyItemAtPath:src toPath:[fallbackDir stringByAppendingPathComponent:f] error:nil];
                viaFile++;
            }
        }
        if (viaFile) {
            int rc = [self runHelper:@[@"prefs", fallbackDir, @"real"] log:log];
            if (rc != 0) [problems addObject:[NSString stringWithFormat:@"preferences (%d)", rc]];
        }
        if (viaCf || viaFile)
            log([NSString stringWithFormat:@"%d preference file(s) restored through cfprefsd, %d copied as files.", viaCf, viaFile]);
    }

    if (problems.count) {
        if (error) *error = [NSString stringWithFormat:@"Some steps had problems: %@. Check the log above.", [problems componentsJoinedByString:@", "]];
        return NO;
    }
    return YES;
}

@end
