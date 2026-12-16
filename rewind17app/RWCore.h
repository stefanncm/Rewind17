// RWCore: everything Rewind17 does that isn't UI.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#define RW_VERSION @"1.3.12"
#define RW_DOMAIN @"com.local.rewind17"

typedef void (^RWLog)(NSString *line);

@interface RWPackage : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *section;
@property (nonatomic, copy) NSString *architecture;
@property (nonatomic, copy) NSString *maintainer;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSString *paragraph;          // raw dpkg status paragraph
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *fields;
@property (nonatomic, assign) BOOL isBase;                 // bootstrap / jailbreak core: never repacked
@property (nonatomic, assign) BOOL isTweak;                // installs tweak, prefs, theme or app files
@property (nonatomic, assign) BOOL autoInstalled;          // apt marked it as a dependency
@property (nonatomic, assign) BOOL hasApp;                 // installs an app in /Applications
// [[alt1, alt2], [dep2], ...] package names from Pre-Depends + Depends
- (NSArray<NSArray<NSString *> *> *)dependencyGroups;
@end

// One dependency group of a package ("a (>= 1) | b"), checked against what is installed.
@interface RWRelation : NSObject
@property (nonatomic, copy) NSString *text;                    // as written in the control field
@property (nonatomic, assign) BOOL satisfied;                  // an installed package fulfils it
@property (nonatomic, copy, nullable) NSString *satisfiedBy;   // that package's id
@property (nonatomic, copy, nullable) NSString *via;           // the provided name, when through Provides
@property (nonatomic, copy, nullable) NSString *note;          // what is wrong (version too old, ...)
@end

@interface RWBackupInfo : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSDate *date;
@property (nonatomic, assign) unsigned long long size;
@property (nonatomic, strong, nullable) NSDictionary *manifest;
@end

@interface RWCore : NSObject
+ (NSString *)jbroot;
+ (NSString *)jb:(NSString *)path;
+ (NSString *)backupsDir;
+ (NSString *)workDir;
+ (NSString *)helperPath;
// @"roothide", @"rootless" or @"unknown"
+ (NSString *)jailbreakType;
// dpkg architecture packages must have here: iphoneos-arm64e (roothide) or iphoneos-arm64 (rootless)
+ (NSString *)packageArchitecture;

// Packages
+ (NSDictionary<NSString *, RWPackage *> *)installedPackages;
+ (NSArray<NSString *> *)filesOfPackage:(NSString *)identifier;
// Installed, non-base dependencies of ids (recursively), not including ids themselves.
+ (NSArray<NSString *> *)dependenciesOf:(NSArray<NSString *> *)ids installed:(NSDictionary<NSString *, RWPackage *> *)installed;
// A control field (Depends, Pre-Depends, Recommends, Conflicts, ...) checked against the installed packages
+ (NSArray<RWRelation *> *)relations:(NSString *)field ofPackage:(RWPackage *)p installed:(NSDictionary<NSString *, RWPackage *> *)installed;
// Installed packages whose Depends/Pre-Depends need p (by its name or a name it provides): @[@{package, field, via}]
+ (NSArray<NSDictionary *> *)packagesNeeding:(RWPackage *)p installed:(NSDictionary<NSString *, RWPackage *> *)installed;
// Ids of installed packages that another installed package depends on (directly or through Provides)
+ (NSSet<NSString *> *)idsNeededByOthers:(NSDictionary<NSString *, RWPackage *> *)installed;
// Needed by another installed package and not an app or part of the jailbreak (AltList, CCSupport, Cephei, llvm…).
+ (BOOL)isDependency:(RWPackage *)p needed:(NSSet<NSString *> *)needed;
// Debian version comparison (<0, 0, >0)
+ (int)compareVersion:(NSString *)a with:(NSString *)b;
// Preference files of the packages: @[@{domain, path, location(jbroot|real)}]
+ (NSArray<NSDictionary *> *)preferenceFilesFor:(NSArray<NSString *> *)ids;

// Backups list
+ (NSArray<RWBackupInfo *> *)savedBackups;
+ (nullable NSDictionary *)manifestOfZip:(NSString *)zipPath;
// Copies a zip into the backups folder. Returns the new path, @"" if an identical copy exists, nil on failure.
+ (nullable NSString *)importZip:(NSString *)path;
+ (NSString *)dateString:(NSDate *)date;
+ (NSString *)sizeString:(unsigned long long)bytes;

// Work (run on a background queue)
+ (nullable NSString *)backupPackages:(NSArray<NSString *> *)selected
                          dependencies:(NSArray<NSString *> *)deps
                           includeDebs:(BOOL)debs
                          includePrefs:(BOOL)prefs
                        includeSources:(BOOL)sources
                                   log:(RWLog)log
                                 error:(NSString *_Nullable *_Nullable)error;
// Can this backup's .deb files be installed on this jailbreak (same roothide/rootless type)?
+ (BOOL)debsFitThisJailbreak:(NSDictionary *)manifest;
// The backup's preference files that belong to these packages.
+ (NSArray<NSDictionary *> *)prefsIn:(NSDictionary *)manifest forPackages:(NSSet<NSString *> *)ids;
+ (nullable NSString *)unpackZip:(NSString *)zipPath error:(NSString *_Nullable *_Nullable)error;
+ (BOOL)restoreFromFolder:(NSString *)folder
                 manifest:(NSDictionary *)manifest
                 packages:(nullable NSArray<NSString *> *)packageIds   // nil = skip packages
                    prefs:(BOOL)prefs
                  sources:(BOOL)sources
                      log:(RWLog)log
                    error:(NSString *_Nullable *_Nullable)error;
+ (void)cleanWorkDir;
// Documents/Rewind17 (before 1.3.7) -> Documents/rewind17
+ (void)moveOldBackupsFolder;

// Logs: every backup and restore is saved to Logs/<kind>-<date>.log as it runs
+ (NSString *)logsDir;
+ (NSString *)startLog:(NSString *)kind;            // creates the file, returns its path
+ (RWLog)loggerWritingTo:(NSString *)path ui:(RWLog)ui;
+ (NSArray<NSString *> *)savedLogs;                 // newest first

// Helper
+ (int)runHelper:(NSArray<NSString *> *)args log:(nullable RWLog)log;
// Starts a userspace reboot in `seconds`, done by the helper (a respring can't stop it).
// Returns the folder to pass to cancelScheduledReboot:/rebootScheduledNow:, nil if it couldn't start.
+ (nullable NSString *)scheduleUserspaceRebootIn:(int)seconds;
+ (void)cancelScheduledReboot:(NSString *)token;
+ (void)rebootScheduledNow:(NSString *)token;
+ (void)userspaceRebootWithCompletion:(void (^)(int code))failed;
@end

NS_ASSUME_NONNULL_END
