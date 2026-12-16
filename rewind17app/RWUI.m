// Rewind17 screens: home (backups list), package picker, backup options, restore, progress log.
#import "RWUI.h"
#import "RWCore.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#pragma mark - Small helpers

static void RWAlert(UIViewController *vc, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}

static void RWShare(UIViewController *vc, NSString *path, UIView *source) {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    share.popoverPresentationController.sourceView = source ?: vc.view;
    if (!source) share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
    [vc presentViewController:share animated:YES completion:nil];
}

static NSUserDefaults *RWDefaults(void) {
    static NSUserDefaults *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        d = [[NSUserDefaults alloc] initWithSuiteName:RW_DOMAIN];
        [d registerDefaults:@{ @"includeDebs": @YES, @"includePrefs": @YES, @"includeSources": @YES }];
    });
    return d;
}

static void RWAskUserspaceReboot(UIViewController *vc, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Later" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Userspace Reboot" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [RWCore userspaceRebootWithCompletion:^(int code) {
            RWAlert(vc, @"Userspace Reboot Failed",
                    [NSString stringWithFormat:@"The helper couldn't do it (code %d). Open the Dopamine app and use Reboot Userspace instead.", code]);
        }];
    }]];
    [vc presentViewController:a animated:YES completion:nil];
}

// After a successful restore: the helper does a userspace reboot in 5 seconds; this popup counts down
// and can cancel it. The helper doesn't depend on the app, so a respring meanwhile doesn't stop it.
static void RWRebootCountdown(UIViewController *vc, NSString *title) {
    NSString *token = [RWCore scheduleUserspaceRebootIn:5];
    if (!token) {
        RWAskUserspaceReboot(vc, title, @"Do a userspace reboot now so the tweaks and settings load?");
        return;
    }
    __block int left = 5;
    NSString *(^text)(void) = ^NSString *{
        return [NSString stringWithFormat:@"Userspace reboot in %d…\nThe log is saved in Documents/rewind17/Logs.", left];
    };
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:text() preferredStyle:UIAlertControllerStyleAlert];
    __block NSTimer *timer = nil;
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
        [timer invalidate]; timer = nil;
        [RWCore cancelScheduledReboot:token];
        RWAlert(vc, @"Reboot Cancelled", @"The tweaks and settings load after a userspace reboot. You can do it later from the Dopamine app.");
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"Reboot Now" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [timer invalidate]; timer = nil;
        [RWCore rebootScheduledNow:token];
    }]];
    [vc presentViewController:a animated:YES completion:^{
        timer = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
            if (--left > 0) { a.message = text(); return; }
            [t invalidate]; timer = nil;
            a.message = @"Rebooting…";
        }];
    }];
}

#pragma mark - Simple list (dependencies, preference files)

@interface RWListController : UITableViewController
@property (nonatomic, strong) NSArray<NSArray<NSString *> *> *rows; // @[title, subtitle]
@property (nonatomic, copy) NSString *footer;
@property (nonatomic, copy) void (^onSelect)(UIViewController *list, NSInteger row);   // set: rows get ⓘ and open details
@end

@implementation RWListController
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return self.rows.count; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s { return self.footer; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"l"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"l"];
    c.textLabel.text = self.rows[ip.row][0];
    c.detailTextLabel.text = self.rows[ip.row].count > 1 ? self.rows[ip.row][1] : nil;
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    c.detailTextLabel.numberOfLines = 0;
    c.selectionStyle = self.onSelect ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    c.accessoryType = self.onSelect ? UITableViewCellAccessoryDetailButton : UITableViewCellAccessoryNone;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (self.onSelect) self.onSelect(self, ip.row);
}
- (void)tableView:(UITableView *)tv accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)ip {
    if (self.onSelect) self.onSelect(self, ip.row);
}
@end

#pragma mark - Saved log viewer

@interface RWLogViewController : UIViewController
@property (nonatomic, copy) NSString *path;
@end

@implementation RWLogViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.path.lastPathComponent.stringByDeletingPathExtension;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UITextView *t = [[UITextView alloc] initWithFrame:self.view.bounds];
    t.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    t.editable = NO;
    t.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    t.textContainerInset = UIEdgeInsetsMake(12, 10, 24, 10);
    t.text = [NSString stringWithContentsOfFile:self.path encoding:NSUTF8StringEncoding error:nil] ?: @"(empty)";
    [self.view addSubview:t];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(share:)];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
}
- (void)share:(UIBarButtonItem *)item {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:self.path]] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = item;
    [self presentViewController:share animated:YES completion:nil];
}
@end

#pragma mark - Progress log

typedef void (^RWFinish)(BOOL ok, NSString *message, NSString *path);
typedef void (^RWWork)(RWLog log, RWFinish finish);

@interface RWProgressController : UIViewController
@property (nonatomic, copy) RWWork work;
@property (nonatomic, copy) void (^onFinish)(RWProgressController *vc, BOOL ok, NSString *message, NSString *path);
@end

@implementation RWProgressController {
    UITextView *_text;
    NSMutableString *_log;
    UIActivityIndicatorView *_spinner;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _log = [NSMutableString string];
    _text = [[UITextView alloc] initWithFrame:self.view.bounds];
    _text.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _text.editable = NO;
    _text.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _text.textContainerInset = UIEdgeInsetsMake(12, 10, 24, 10);
    [self.view addSubview:_text];
    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [_spinner startAnimating];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:_spinner];
    self.navigationItem.hidesBackButton = YES;
    self.modalInPresentation = YES;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.work) return;
    RWWork work = self.work;
    self.work = nil;
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    __weak RWProgressController *weakSelf = self;
    RWLog log = ^(NSString *line) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf append:line]; });
    };
    RWFinish finish = ^(BOOL ok, NSString *message, NSString *path) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf finished:ok message:message path:path]; });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ work(log, finish); });
}
- (void)append:(NSString *)line {
    [_log appendFormat:@"%@\n", line];
    _text.text = _log;
    if (_text.contentSize.height > _text.bounds.size.height)
        [_text scrollRangeToVisible:NSMakeRange(_log.length ? _log.length - 1 : 0, 1)];
}
- (void)finished:(BOOL)ok message:(NSString *)message path:(NSString *)path {
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    [self append:ok ? @"\n✓ Done." : [NSString stringWithFormat:@"\n✗ %@", message ?: @"Failed."]];
    self.navigationItem.hidesBackButton = NO;
    self.modalInPresentation = NO;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAction target:self action:@selector(shareLog:)];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Done" style:UIBarButtonItemStyleDone target:self action:@selector(done)];
    if (self.onFinish) self.onFinish(self, ok, message, path);
}
- (void)shareLog:(UIBarButtonItem *)item {
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[_log.copy] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = item;
    [self presentViewController:share animated:YES completion:nil];
}
- (void)done { [self.navigationController popToRootViewControllerAnimated:YES]; }
@end

#pragma mark - Backup options

@interface RWBackupController : UITableViewController
@property (nonatomic, strong) NSArray<NSString *> *selected;
@property (nonatomic, strong) NSDictionary<NSString *, RWPackage *> *installed;
@end

@implementation RWBackupController {
    NSArray<NSString *> *_deps;
    NSArray<NSDictionary *> *_prefs;
    BOOL _loading;
}
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"New Backup";
    _loading = YES;
    NSArray *sel = self.selected;
    NSDictionary<NSString *, RWPackage *> *inst = self.installed;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *added = [RWCore dependenciesOf:sel installed:inst];
        NSArray *prefs = [RWCore preferenceFilesFor:[sel arrayByAddingObjectsFromArray:added]];
        // Show by kind, not by how it got in: a dependency you ticked yourself is listed under Dependencies.
        NSSet *needed = [RWCore idsNeededByOthers:inst];
        NSMutableArray *tweaks = [NSMutableArray array], *deps = [NSMutableArray array];
        for (NSString *i in sel) [([RWCore isDependency:inst[i] needed:needed] ? deps : tweaks) addObject:i];
        for (NSString *i in added) {
            if (inst[i].hasApp) { if (![tweaks containsObject:i]) [tweaks addObject:i]; }   // Airaw, Filza...
            else if (![deps containsObject:i]) [deps addObject:i];
        }
        [deps sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [(inst[a].name ?: a) caseInsensitiveCompare:(inst[b].name ?: b)]; }];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.selected = tweaks;
            self->_deps = deps;
            self->_prefs = prefs;
            self->_loading = NO;
            [self.tableView reloadData];
        });
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return s == 0 ? 2 : s == 1 ? 3 : 1; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return s == 0 ? @"Packages" : s == 1 ? @"Include" : nil; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == 0) return @"Every dependency the selected tweaks need is included (patchloader, PreferenceLoader, ElleKit, libraries…), so a restore works offline. Only the packages a fresh Dopamine install already comes with (dpkg, apt, Sileo, Procursus basics…) and the device's firmware entry are left out.";
    if (s == 1) return @"With .deb files the restore works offline. Debs come from the apt/Sileo cache when possible, otherwise they're rebuilt from the installed files.";
    return [NSString stringWithFormat:@"Saved as a dated .zip in %@", [RWCore backupsDir]];
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    NSString *wait = _loading ? @"…" : nil;
    if (ip.section == 0) {
        c.textLabel.text = ip.row == 0 ? @"Tweaks & Apps" : @"Dependencies";
        c.detailTextLabel.text = wait ?: (ip.row == 0 ? @(self.selected.count).stringValue : @(_deps.count).stringValue);
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (ip.section == 1) {
        NSArray *titles = @[@".deb Files (offline restore)", @"Preferences", @"Sileo Sources"];
        NSArray *keys = @[@"includeDebs", @"includePrefs", @"includeSources"];
        c.textLabel.text = titles[ip.row];
        if (ip.row == 1) c.detailTextLabel.text = wait ?: [NSString stringWithFormat:@"%lu files", (unsigned long)_prefs.count];
        UISwitch *sw = [UISwitch new];
        sw.on = [RWDefaults() boolForKey:keys[ip.row]];
        sw.tag = ip.row;
        [sw addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
        c.accessoryView = sw;
        // the Preferences row opens the list of files found; the others only toggle
        if (ip.row != 1) c.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        c.textLabel.text = @"Create Backup";
        c.textLabel.textColor = _loading ? UIColor.secondaryLabelColor : self.view.tintColor;
        c.textLabel.font = [UIFont boldSystemFontOfSize:17];
    }
    return c;
}
- (void)openDetails:(RWPackage *)p from:(UIViewController *)list {
    UITableViewController *d = [NSClassFromString(@"RWPackageDetailController") new];
    [d setValue:p forKey:@"package"];
    [d setValue:self.installed forKey:@"installed"];
    [list.navigationController pushViewController:d animated:YES];
}
- (void)toggled:(UISwitch *)sw {
    NSArray *keys = @[@"includeDebs", @"includePrefs", @"includeSources"];
    [RWDefaults() setBool:sw.on forKey:keys[sw.tag]];
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (_loading) return;
    if (ip.section == 0) {
        RWListController *l = [RWListController new];
        NSArray *ids = ip.row == 0 ? self.selected : _deps;
        NSDictionary<NSString *, RWPackage *> *inst = self.installed;
        NSMutableArray *rows = [NSMutableArray array];
        for (NSString *i in ids) {
            RWPackage *p = inst[i];
            NSString *sub = [NSString stringWithFormat:@"%@ • %@", i, p.version ?: @""];
            if (ip.row == 1 && p) {
                // which installed packages need it: "Needed by: Cylinder, Velvet 2"
                NSMutableArray *names = [NSMutableArray array];
                for (NSDictionary *n in [RWCore packagesNeeding:p installed:inst]) {
                    RWPackage *q = n[@"package"];
                    if (q.name && ![names containsObject:q.name]) [names addObject:q.name];
                }
                [names sortUsingSelector:@selector(caseInsensitiveCompare:)];
                if (names.count) sub = [sub stringByAppendingFormat:@"\nNeeded by: %@", [names componentsJoinedByString:@", "]];
            }
            [rows addObject:@[p.name ?: i, sub]];
        }
        l.rows = rows;
        __weak typeof(self) weakSelf = self;
        l.onSelect = ^(UIViewController *list, NSInteger row) {
            RWPackage *p = inst[ids[row]];
            if (!p || !weakSelf) return;
            [weakSelf openDetails:p from:list];
        };
        l.title = ip.row == 0 ? @"Tweaks & Apps" : @"Dependencies";
        if (!rows.count) l.footer = @"None.";
        [self.navigationController pushViewController:l animated:YES];
    } else if (ip.section == 1 && ip.row == 1) {
        RWListController *l = [RWListController new];
        NSMutableArray *rows = [NSMutableArray array];
        for (NSDictionary *p in _prefs)
            [rows addObject:@[p[@"domain"], [p[@"location"] isEqualToString:@"jbroot"] ? @"jbroot /var/mobile/Library/Preferences" : @"/var/mobile/Library/Preferences"]];
        l.rows = rows;
        l.title = @"Preferences";
        l.footer = rows.count ? @"Apple's own com.apple.* files are never included." : @"No preference files found for these packages.";
        [self.navigationController pushViewController:l animated:YES];
    } else if (ip.section == 2) {
        [self start];
    }
}
- (void)start {
    NSArray *sel = self.selected, *deps = _deps;
    BOOL debs = [RWDefaults() boolForKey:@"includeDebs"], prefs = [RWDefaults() boolForKey:@"includePrefs"], sources = [RWDefaults() boolForKey:@"includeSources"];
    RWProgressController *p = [RWProgressController new];
    p.title = @"Backing Up";
    p.work = ^(RWLog ui, RWFinish finish) {
        NSString *logPath = [RWCore startLog:@"backup"];
        RWLog log = [RWCore loggerWritingTo:logPath ui:ui];
        NSString *err = nil;
        NSString *zip = [RWCore backupPackages:sel dependencies:deps includeDebs:debs includePrefs:prefs includeSources:sources log:log error:&err];
        [RWCore loggerWritingTo:logPath ui:nil](zip ? @"\n✓ Done." : [NSString stringWithFormat:@"\n✗ %@", err ?: @"Failed."]);
        finish(zip != nil, err, zip);
    };
    p.onFinish = ^(RWProgressController *vc, BOOL ok, NSString *message, NSString *path) {
        vc.title = ok ? @"Backup Saved" : @"Backup Failed";
        if (!ok) { RWAlert(vc, @"Backup Failed", message ?: @"Unknown error."); return; }
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Backup Saved" message:path.lastPathComponent preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Share…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { RWShare(vc, path, nil); }]];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    };
    [self.navigationController pushViewController:p animated:YES];
}
@end

#pragma mark - Package details

@interface RWPackageDetailController : UITableViewController
@property (nonatomic, strong) RWPackage *package;
@property (nonatomic, strong) NSDictionary<NSString *, RWPackage *> *installed;
@end

@implementation RWPackageDetailController {
    NSMutableArray<NSString *> *_titles;     // section titles
    NSMutableArray<NSArray *> *_rows;        // per section: @[@{title, detail, color, target}]
}
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.package.name;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    [self build];
}
- (NSDictionary *)row:(NSString *)title detail:(NSString *)detail color:(UIColor *)color target:(NSString *)target {
    NSMutableDictionary *d = [@{ @"title": title ?: @"", @"detail": detail ?: @"" } mutableCopy];
    if (color) d[@"color"] = color;
    if (target && self.installed[target] && ![target isEqualToString:self.package.identifier]) d[@"target"] = target;
    return d;
}
- (NSString *)describe:(NSString *)ident {
    RWPackage *p = self.installed[ident];
    return p ? [NSString stringWithFormat:@"%@ %@", p.name, p.version] : ident;
}
- (void)build {
    RWPackage *p = self.package;
    NSDictionary *f = p.fields;
    _titles = [NSMutableArray array];
    _rows = [NSMutableArray array];

    NSMutableArray *info = [NSMutableArray array];
    [info addObject:[self row:@"Package" detail:p.identifier color:nil target:nil]];
    [info addObject:[self row:@"Version" detail:p.version color:nil target:nil]];
    if (p.architecture.length) [info addObject:[self row:@"Architecture" detail:p.architecture color:nil target:nil]];
    if (p.section.length) [info addObject:[self row:@"Section" detail:p.section color:nil target:nil]];
    if (p.maintainer.length) [info addObject:[self row:@"Maintainer" detail:p.maintainer color:nil target:nil]];
    if ([f[@"Author"] length]) [info addObject:[self row:@"Author" detail:f[@"Author"] color:nil target:nil]];
    if ([f[@"Installed-Size"] length])
        [info addObject:[self row:@"Installed size" detail:[RWCore sizeString:(unsigned long long)[f[@"Installed-Size"] longLongValue] * 1024] color:nil target:nil]];
    NSString *kind = p.isBase ? @"Part of the jailbreak" : p.hasApp ? @"App" : p.isTweak ? @"Tweak" : @"Package";
    if (p.autoInstalled) kind = [kind stringByAppendingString:@" • installed as a dependency"];
    [info addObject:[self row:@"Kind" detail:kind color:nil target:nil]];
    [_titles addObject:@"Package"];
    [_rows addObject:info];

    NSString *desc = [f[@"Description"] stringByReplacingOccurrencesOfString:@"\n ." withString:@"\n"];
    if (desc.length) {
        [_titles addObject:@"Description"];
        [_rows addObject:@[[self row:[desc stringByReplacingOccurrencesOfString:@"\n " withString:@"\n"] detail:nil color:nil target:nil]]];
    }

    // relations
    for (NSString *field in @[@"Pre-Depends", @"Depends", @"Recommends", @"Conflicts", @"Breaks"]) {
        NSArray<RWRelation *> *rels = [RWCore relations:field ofPackage:p installed:self.installed];
        if (!rels.count) continue;
        BOOL negative = [field isEqualToString:@"Conflicts"] || [field isEqualToString:@"Breaks"];
        BOOL optional = [field isEqualToString:@"Recommends"];
        NSMutableArray *rows = [NSMutableArray array];
        NSUInteger bad = 0;
        for (RWRelation *r in rels) {
            NSString *detail;
            UIColor *color;
            if (negative) {
                if (r.satisfied) { detail = [NSString stringWithFormat:@"⚠︎ installed: %@%@", [self describe:r.satisfiedBy], r.via ? [NSString stringWithFormat:@" (provides %@)", r.via] : @""]; color = UIColor.systemOrangeColor; bad++; }
                else { detail = @"✓ not installed"; color = UIColor.systemGreenColor; }
            } else if (r.satisfied) {
                detail = r.via ? [NSString stringWithFormat:@"✓ %@ ← %@ (provides it)", r.via, [self describe:r.satisfiedBy]]
                               : [NSString stringWithFormat:@"✓ installed: %@", [self describe:r.satisfiedBy]];
                color = UIColor.systemGreenColor;
            } else if (r.note) {
                detail = [@"⚠︎ " stringByAppendingString:r.note];
                color = UIColor.systemOrangeColor;
                bad++;
            } else {
                detail = optional ? @"– not installed (optional)" : @"✗ missing";
                color = optional ? UIColor.secondaryLabelColor : UIColor.systemRedColor;
                if (!optional) bad++;
            }
            [rows addObject:[self row:r.text detail:detail color:color target:r.satisfiedBy]];
        }
        NSString *title = negative ? (bad ? [NSString stringWithFormat:@"%@ (%lu installed!)", field, (unsigned long)bad] : field)
                                   : (optional ? field : [NSString stringWithFormat:@"%@ (%lu of %lu met)", field, (unsigned long)(rels.count - bad), (unsigned long)rels.count]);
        [_titles addObject:title];
        [_rows addObject:rows];
    }

    if ([f[@"Provides"] length]) {
        NSMutableArray *rows = [NSMutableArray array];
        for (NSString *part in [f[@"Provides"] componentsSeparatedByString:@","]) {
            NSString *t = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (t.length) [rows addObject:[self row:t detail:nil color:nil target:nil]];
        }
        [_titles addObject:@"Provides"];
        [_rows addObject:rows];
    }

    NSArray *needed = [RWCore packagesNeeding:p installed:self.installed];
    NSMutableArray *rows = [NSMutableArray array];
    for (NSDictionary *n in needed) {
        RWPackage *q = n[@"package"];
        NSString *how = [n[@"via"] length] ? [NSString stringWithFormat:@"%@ %@ (provided by this package)", n[@"field"], n[@"via"]] : n[@"field"];
        [rows addObject:[self row:[NSString stringWithFormat:@"%@ %@", q.name, q.version] detail:how color:nil target:q.identifier]];
    }
    if (!rows.count) [rows addObject:[self row:@"Nothing installed depends on it" detail:nil color:UIColor.secondaryLabelColor target:nil]];
    [_titles addObject:[NSString stringWithFormat:@"Needed by (%lu)", (unsigned long)needed.count]];
    [_rows addObject:rows];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return _rows.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return _rows[s].count; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return _titles[s]; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    return s == (NSInteger)_rows.count - 1 ? @"Read from dpkg's status file in the jailbreak. Tap a package to see its details." : nil;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    NSDictionary *r = _rows[ip.section][ip.row];
    BOOL info = ip.section == 0;
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:(info ? UITableViewCellStyleValue1 : UITableViewCellStyleSubtitle) reuseIdentifier:nil];
    c.textLabel.text = r[@"title"];
    c.textLabel.numberOfLines = 0;
    c.detailTextLabel.text = [r[@"detail"] length] ? r[@"detail"] : nil;
    c.detailTextLabel.numberOfLines = 0;
    c.detailTextLabel.textColor = r[@"color"] ?: UIColor.secondaryLabelColor;
    if (!info && !c.detailTextLabel.text && r[@"color"]) c.textLabel.textColor = r[@"color"];
    if (info) { c.detailTextLabel.numberOfLines = 2; c.textLabel.numberOfLines = 1; }
    if ([_titles[ip.section] isEqualToString:@"Description"]) c.textLabel.font = [UIFont systemFontOfSize:15];
    c.accessoryType = r[@"target"] ? UITableViewCellAccessoryDisclosureIndicator : UITableViewCellAccessoryNone;
    c.selectionStyle = r[@"target"] ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *target = _rows[ip.section][ip.row][@"target"];
    if (!target) return;
    RWPackageDetailController *d = [RWPackageDetailController new];
    d.package = self.installed[target];
    d.installed = self.installed;
    [self.navigationController pushViewController:d animated:YES];
}
@end

#pragma mark - Package picker

@interface RWPickerController : UITableViewController <UISearchResultsUpdating>
@end

@implementation RWPickerController {
    NSDictionary<NSString *, RWPackage *> *_installed;
    NSSet<NSString *> *_needed;                 // ids another installed package depends on
    NSArray<NSString *> *_titles;               // section titles
    NSArray<NSArray<RWPackage *> *> *_sections; // Tweaks, Dependencies (, Other packages)
    NSMutableSet<NSString *> *_selected;
    NSSet<NSString *> *_auto;                   // dependencies the selection pulls in (gray checkmark)
    UISegmentedControl *_filter;
    UISearchController *_search;
}
- (instancetype)init { return [super initWithStyle:UITableViewStylePlain]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    _selected = [NSMutableSet set];
    _filter = [[UISegmentedControl alloc] initWithItems:@[@"Tweaks", @"All Packages"]];
    _filter.selectedSegmentIndex = 0;
    [_filter addTarget:self action:@selector(refilter) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = _filter;
    _search = [[UISearchController alloc] initWithSearchResultsController:nil];
    _search.searchResultsUpdater = self;
    _search.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = _search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Next" style:UIBarButtonItemStyleDone target:self action:@selector(next)];
    self.tableView.rowHeight = 58;
    _installed = [RWCore installedPackages];
    _needed = [RWCore idsNeededByOthers:_installed];
    [self refilter];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.navigationController.toolbarHidden = NO;
    [self updateToolbar];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.navigationController.toolbarHidden = YES;
}
- (void)updateSearchResultsForSearchController:(UISearchController *)sc { [self refilter]; }

// Needed by another installed package (AltList, CCSupport, Cephei, libraries…), like HelloJailPort.
// Apps (Filza, Airaw…) and jailbreak packages never count.
- (BOOL)isDependency:(RWPackage *)p { return [RWCore isDependency:p needed:_needed]; }
- (void)refilter {
    NSString *q = _search.searchBar.text.lowercaseString;
    BOOL all = _filter.selectedSegmentIndex == 1;
    NSMutableArray *tweaks = [NSMutableArray array], *deps = [NSMutableArray array], *other = [NSMutableArray array];
    for (RWPackage *p in _installed.allValues) {
        if (q.length && [p.name.lowercaseString rangeOfString:q].location == NSNotFound &&
            [p.identifier rangeOfString:q].location == NSNotFound) continue;
        if ([self isDependency:p]) [deps addObject:p];
        else if (!p.isBase && p.isTweak) [tweaks addObject:p];
        else if (all) [other addObject:p];
    }
    NSComparator byName = ^NSComparisonResult(RWPackage *a, RWPackage *b) { return [a.name caseInsensitiveCompare:b.name]; };
    [tweaks sortUsingComparator:byName];
    [deps sortUsingComparator:byName];
    [other sortUsingComparator:byName];
    NSMutableArray *titles = [NSMutableArray array], *sections = [NSMutableArray array];
    if (tweaks.count) { [titles addObject:[NSString stringWithFormat:@"Tweaks (%lu)", (unsigned long)tweaks.count]]; [sections addObject:tweaks]; }
    if (deps.count) { [titles addObject:[NSString stringWithFormat:@"Dependencies (%lu)", (unsigned long)deps.count]]; [sections addObject:deps]; }
    if (other.count) { [titles addObject:[NSString stringWithFormat:@"Jailbreak & other packages (%lu)", (unsigned long)other.count]]; [sections addObject:other]; }
    _titles = titles;
    _sections = sections;
    [self updateToolbar];
    [self.tableView reloadData];
}
- (NSArray<RWPackage *> *)tweakRows {
    for (NSUInteger i = 0; i < _titles.count; i++) if ([_titles[i] hasPrefix:@"Tweaks"]) return _sections[i];
    return @[];
}
- (void)updateToolbar {
    [self updateAuto];
    NSArray *tweaks = [self tweakRows];
    BOOL allSelected = tweaks.count > 0;
    for (RWPackage *p in tweaks) if (![_selected containsObject:p.identifier]) { allSelected = NO; break; }
    UIBarButtonItem *toggle = [[UIBarButtonItem alloc] initWithTitle:allSelected ? @"Select None" : @"Select All Tweaks"
                                                               style:UIBarButtonItemStylePlain target:self action:@selector(toggleAll)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *count = [[UIBarButtonItem alloc] initWithTitle:(_auto.count ? [NSString stringWithFormat:@"%lu selected + %lu needed", (unsigned long)_selected.count, (unsigned long)_auto.count]
                                                                            : [NSString stringWithFormat:@"%lu selected", (unsigned long)_selected.count])
                                                              style:UIBarButtonItemStylePlain target:nil action:nil];
    count.enabled = NO;
    self.toolbarItems = @[toggle, flex, count];
    self.navigationItem.rightBarButtonItem.enabled = _selected.count > 0;
}
- (void)toggleAll {
    NSArray *tweaks = [self tweakRows];
    BOOL allSelected = tweaks.count > 0;
    for (RWPackage *p in tweaks) if (![_selected containsObject:p.identifier]) { allSelected = NO; break; }
    if (allSelected) [_selected removeAllObjects];
    else for (RWPackage *p in tweaks) [_selected addObject:p.identifier];
    [self updateToolbar];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return MAX((NSInteger)_sections.count, 1); }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return _sections.count ? _sections[s].count : 0; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    if (!_sections.count) return _installed.count ? @"No packages match." : @"Couldn't read the dpkg status file.";
    return _titles[s];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (!_sections.count || ![_titles[s] hasPrefix:@"Dependencies"]) return nil;
    return @"Needed by other installed packages. Each one is added to the backup automatically when something that needs it is backed up, so you don't have to select them.";
}
- (void)updateAuto {
    NSMutableSet *a = [NSMutableSet setWithArray:[RWCore dependenciesOf:_selected.allObjects installed:_installed]];
    [a minusSet:_selected];
    _auto = a;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"p"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"p"];
    RWPackage *p = _sections[ip.section][ip.row];
    c.textLabel.text = p.name;
    NSString *extra = p.isBase ? @" • core" : @"";
    c.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@%@", p.version, p.section.length ? p.section : p.identifier, extra];
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    BOOL on = [_selected containsObject:p.identifier], pulled = !on && [_auto containsObject:p.identifier];
    if (pulled) c.detailTextLabel.text = [c.detailTextLabel.text stringByAppendingString:@" • included automatically"];
    c.imageView.image = [UIImage systemImageNamed:(on || pulled) ? @"checkmark.circle.fill" : @"circle"];
    c.imageView.tintColor = on ? self.view.tintColor : pulled ? UIColor.systemGrayColor : UIColor.tertiaryLabelColor;
    c.accessoryType = UITableViewCellAccessoryDetailButton;   // ⓘ = package details
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *ident = _sections[ip.section][ip.row].identifier;
    if ([_selected containsObject:ident]) [_selected removeObject:ident]; else [_selected addObject:ident];
    [self updateToolbar];
    [tv reloadData];   // dependencies of the selection get their gray checkmark
}
- (void)tableView:(UITableView *)tv accessoryButtonTappedForRowWithIndexPath:(NSIndexPath *)ip {
    RWPackageDetailController *d = [RWPackageDetailController new];
    d.package = _sections[ip.section][ip.row];
    d.installed = _installed;
    [self.navigationController pushViewController:d animated:YES];
}
- (void)next {
    if (!_selected.count) return;
    RWBackupController *b = [RWBackupController new];
    b.installed = _installed;
    b.selected = [_selected.allObjects sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)];
    [self.navigationController pushViewController:b animated:YES];
}
@end

#pragma mark - Restore

@interface RWRestoreController : UITableViewController
@property (nonatomic, copy) NSString *zipPath;
@property (nonatomic, assign) BOOL importFirst;   // copy the zip into the backups folder when the restore starts
@property (nonatomic, weak) RWHomeController *home;
@end

@implementation RWRestoreController {
    NSString *_folder;
    NSDictionary *_manifest;
    NSDictionary<NSString *, RWPackage *> *_installed;
    NSMutableSet<NSString *> *_chosen;
    NSArray<NSDictionary *> *_packages;
    BOOL _doPrefs, _doSources, _prefsOnly;
    NSDictionary<NSString *, NSNumber *> *_prefCount;   // package id -> preference files in the backup
    NSString *_loadError;
}
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Restore";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Restore" style:UIBarButtonItemStyleDone target:self action:@selector(confirm)];
    self.navigationItem.rightBarButtonItem.enabled = NO;
    NSString *zip = self.zipPath;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = nil;
        NSString *folder = [RWCore unpackZip:zip error:&err];
        NSDictionary *manifest = nil;
        if (folder) {
            NSData *d = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:@"manifest.json"]];
            manifest = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (![manifest isKindOfClass:NSDictionary.class]) { manifest = nil; err = @"The backup's manifest.json can't be read."; }
        }
        NSDictionary *installed = [RWCore installedPackages];
        dispatch_async(dispatch_get_main_queue(), ^{ [self loadedFolder:folder manifest:manifest installed:installed error:err]; });
    });
}
- (void)loadedFolder:(NSString *)folder manifest:(NSDictionary *)manifest installed:(NSDictionary *)installed error:(NSString *)err {
    _folder = folder;
    _manifest = manifest;
    _installed = installed;
    _loadError = manifest ? nil : (err ?: @"Unknown error.");
    _chosen = [NSMutableSet set];
    NSMutableArray *pkgs = [NSMutableArray array];
    for (NSDictionary *e in manifest[@"packages"]) {
        if (![e isKindOfClass:NSDictionary.class] || ![e[@"id"] isKindOfClass:NSString.class]) continue;
        [pkgs addObject:e];
        [_chosen addObject:e[@"id"]];   // everything checked: missing ones install, installed ones get their preferences back
    }
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    for (NSDictionary *e in pkgs) {
        NSUInteger n = [RWCore prefsIn:manifest forPackages:[NSSet setWithObject:e[@"id"]]].count;
        if (n) counts[e[@"id"]] = @(n);
    }
    _prefCount = counts;
    [pkgs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(a[@"name"] ?: a[@"id"]) caseInsensitiveCompare:(b[@"name"] ?: b[@"id"])];
    }];
    _packages = pkgs;
    _doPrefs = [manifest[@"prefs"] count] > 0;
    _doSources = [manifest[@"sources"] count] > 0;
    self.navigationItem.rightBarButtonItem.enabled = manifest != nil;
    [self.tableView reloadData];
}
- (NSArray<NSString *> *)warnings {
    NSMutableArray *w = [NSMutableArray array];
    BOOL fits = [RWCore debsFitThisJailbreak:_manifest];
    if (!fits)
        [w addObject:[NSString stringWithFormat:@"Made on a %@ jailbreak; this one is %@. The backup's .deb files can't be used here, so every package is installed from your sources (they must offer a %@ version). Preferences and sources still restore.",
                      _manifest[@"jailbreak"] ?: @"roothide", [RWCore jailbreakType], [RWCore jailbreakType]]];
    NSString *ios = _manifest[@"iOS"];
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    if ([ios isKindOfClass:NSString.class] && [ios integerValue] != v.majorVersion)
        [w addObject:[NSString stringWithFormat:@"Made on iOS %@; this device runs iOS %ld.%ld. Some tweaks only work on one iOS version.", ios, (long)v.majorVersion, (long)v.minorVersion]];
    if (fits) {
        NSString *want = [RWCore packageArchitecture];
        for (NSDictionary *e in _packages) {
            NSString *arch = e[@"architecture"];
            if ([arch isKindOfClass:NSString.class] && arch.length && ![arch isEqualToString:want] && ![arch isEqualToString:@"all"] && e[@"deb"])
                [w addObject:[NSString stringWithFormat:@"%@ is built for %@, not %@.", e[@"name"] ?: e[@"id"], arch, want]];
        }
    }
    return w;
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return _manifest ? 5 : 1; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (!_manifest) return 1;
    if (s == 0) return 3;
    if (s == 1) return [self warnings].count;
    if (s == 2) return 3;
    if (s == 3) return _packages.count ? 1 : 0;
    return _packages.count;
}
- (NSUInteger)toInstallCount {
    NSUInteger n = 0;
    for (NSString *i in _chosen) if (!_installed[i]) n++;
    return n;
}
- (BOOL)allChosen { return _chosen.count == _packages.count; }
- (NSArray<NSDictionary *> *)chosenPrefs {
    // every package checked: all of the backup's preference files, also ones no package claims
    if ([self allChosen]) return [_manifest[@"prefs"] isKindOfClass:NSArray.class] ? _manifest[@"prefs"] : @[];
    return [RWCore prefsIn:_manifest forPackages:_chosen];
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    if (!_manifest) return nil;
    if (s == 0) return @"Backup";
    if (s == 1) return [self warnings].count ? @"Warnings" : nil;
    if (s == 2) return @"Restore";
    if (s == 3) return nil;
    return _prefsOnly ? [NSString stringWithFormat:@"Packages (%lu checked)", (unsigned long)_chosen.count]
                      : [NSString stringWithFormat:@"Packages (%lu to install)", (unsigned long)[self toInstallCount]];
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (!_manifest) return nil;
    if (s == 2) return _prefsOnly
        ? @"Only the preferences of the checked packages are restored. Nothing is installed and sources aren't touched."
        : @"Checked packages that are missing are installed; checked packages you already have get their preferences back. Sources are merged with yours (nothing is removed). Preferences overwrite the current files of the same name.";
    if (s == 4) return @"Close Sileo before restoring.";
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:(ip.section == 4 ? UITableViewCellStyleSubtitle : UITableViewCellStyleValue1) reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (!_manifest) {
        c.textLabel.text = _loadError ? _loadError : @"Opening backup…";
        c.textLabel.numberOfLines = 0;
        if (!_loadError) {
            UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [sp startAnimating];
            c.accessoryView = sp;
        }
        return c;
    }
    if (ip.section == 0) {
        NSNumber *unix = _manifest[@"createdUnix"];
        if (ip.row == 0) { c.textLabel.text = @"Created"; c.detailTextLabel.text = [unix isKindOfClass:NSNumber.class] ? [RWCore dateString:[NSDate dateWithTimeIntervalSince1970:unix.doubleValue]] : @"?"; }
        if (ip.row == 1) { c.textLabel.text = @"Device"; c.detailTextLabel.text = [NSString stringWithFormat:@"%@, iOS %@", _manifest[@"device"] ?: @"?", _manifest[@"iOS"] ?: @"?"]; }
        if (ip.row == 2) { c.textLabel.text = @"File"; c.detailTextLabel.text = self.zipPath.lastPathComponent; }
    } else if (ip.section == 1) {
        c.textLabel.text = [self warnings][ip.row];
        c.textLabel.numberOfLines = 0;
        c.textLabel.textColor = UIColor.systemOrangeColor;
    } else if (ip.section == 2 && ip.row == 0) {
        UISegmentedControl *mode = [[UISegmentedControl alloc] initWithItems:@[@"Checked Items", @"Preferences Only"]];
        mode.selectedSegmentIndex = _prefsOnly ? 1 : 0;
        [mode addTarget:self action:@selector(modeChanged:) forControlEvents:UIControlEventValueChanged];
        mode.translatesAutoresizingMaskIntoConstraints = NO;
        [c.contentView addSubview:mode];
        [NSLayoutConstraint activateConstraints:@[
            [mode.leadingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.leadingAnchor],
            [mode.trailingAnchor constraintEqualToAnchor:c.contentView.layoutMarginsGuide.trailingAnchor],
            [mode.topAnchor constraintEqualToAnchor:c.contentView.topAnchor constant:8],
            [mode.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor constant:-8]]];
    } else if (ip.section == 2) {
        UISwitch *sw = [UISwitch new];
        sw.tag = ip.row;
        [sw addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
        if (ip.row == 1) {
            c.textLabel.text = [NSString stringWithFormat:@"Sources (%lu files)", (unsigned long)[_manifest[@"sources"] count]];
            sw.on = _doSources && !_prefsOnly;
            sw.enabled = [_manifest[@"sources"] count] > 0 && !_prefsOnly;
        } else {
            NSUInteger n = [self chosenPrefs].count, total = [_manifest[@"prefs"] count];
            c.textLabel.text = @"Preferences";
            c.detailTextLabel.text = [NSString stringWithFormat:@"%lu of %lu files", (unsigned long)n, (unsigned long)total];
            sw.on = _doPrefs || _prefsOnly;
            sw.enabled = total > 0 && !_prefsOnly;
        }
        if (!sw.enabled) c.textLabel.textColor = UIColor.secondaryLabelColor;
        c.accessoryView = sw;
    } else if (ip.section == 3) {
        c.textLabel.text = [self allChosen] ? @"Uncheck All" : @"Check All";
        c.textLabel.textColor = self.view.tintColor;
        c.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else {
        NSDictionary *e = _packages[ip.row];
        RWPackage *have = _installed[e[@"id"]];
        BOOL on = [_chosen containsObject:e[@"id"]];
        NSUInteger prefs = [_prefCount[e[@"id"]] unsignedIntegerValue];
        c.textLabel.text = e[@"name"] ?: e[@"id"];
        NSString *how = have ? [NSString stringWithFormat:@"installed (%@)", have.version]
                      : (!e[@"deb"] || ![RWCore debsFitThisJailbreak:_manifest]) ? @"from sources"
                      : [e[@"debMissingFiles"] intValue] > 0 ? [NSString stringWithFormat:@"offline .deb, %d files missing", [e[@"debMissingFiles"] intValue]]
                      : @"offline .deb";
        if (_prefsOnly) how = prefs ? [NSString stringWithFormat:@"%lu preference file%@", (unsigned long)prefs, prefs == 1 ? @"" : @"s"] : @"no preference files";
        NSString *extra = (!_prefsOnly && prefs) ? [NSString stringWithFormat:@" • %lu pref%@", (unsigned long)prefs, prefs == 1 ? @"" : @"s"] : @"";
        c.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@%@%@", e[@"version"] ?: @"", how, extra, [e[@"selected"] boolValue] ? @"" : @" • dependency"];
        c.detailTextLabel.numberOfLines = 0;
        if (have && !_prefsOnly) c.textLabel.textColor = UIColor.secondaryLabelColor;
        c.selectionStyle = UITableViewCellSelectionStyleDefault;
        c.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    }
    return c;
}
- (void)modeChanged:(UISegmentedControl *)seg {
    _prefsOnly = seg.selectedSegmentIndex == 1;
    [self.tableView reloadData];
}
- (void)toggled:(UISwitch *)sw { if (sw.tag == 1) _doSources = sw.on; else _doPrefs = sw.on; }
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (!_manifest) return;
    if (ip.section == 3) {
        if ([self allChosen]) [_chosen removeAllObjects];
        else for (NSDictionary *e in _packages) [_chosen addObject:e[@"id"]];
    } else if (ip.section == 4) {
        NSString *ident = _packages[ip.row][@"id"];
        if ([_chosen containsObject:ident]) [_chosen removeObject:ident]; else [_chosen addObject:ident];
    } else return;
    [tv reloadData];   // reloading only some sections left doubled rows on screen
}
- (void)confirm {
    NSUInteger install = _prefsOnly ? 0 : [self toInstallCount];
    BOOL prefs = (_prefsOnly || _doPrefs) && [self chosenPrefs].count > 0;
    BOOL sources = !_prefsOnly && _doSources && [_manifest[@"sources"] count] > 0;
    if (!install && !prefs && !sources) {
        RWAlert(self, @"Restore", _prefsOnly ? @"None of the checked packages have preference files in this backup." : @"Nothing is selected to restore.");
        return;
    }
    NSMutableArray *parts = [NSMutableArray array];
    if (install) [parts addObject:[NSString stringWithFormat:@"install %lu package(s)", (unsigned long)install]];
    if (sources) [parts addObject:@"merge its sources"];
    if (prefs) [parts addObject:[NSString stringWithFormat:@"overwrite %lu preference file(s)", (unsigned long)[self chosenPrefs].count]];
    NSString *list = parts.count > 1 ? [[[parts subarrayWithRange:NSMakeRange(0, parts.count - 1)] componentsJoinedByString:@", "] stringByAppendingFormat:@" and %@", parts.lastObject] : parts.firstObject;
    NSString *msg = [NSString stringWithFormat:@"%@%@ from this backup?\n\nWhen the restore finishes successfully, your device does a userspace reboot (5 second countdown, which you can cancel). Close Sileo first.",
                     [[list substringToIndex:1] uppercaseString], [list substringFromIndex:1]];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Restore Backup" message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Restore" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { [self start]; }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)start {
    if (self.importFirst) {
        NSString *imported = [RWCore importZip:self.zipPath];
        self.importFirst = NO;
        [self.home reload];
        if (!imported) RWAlert(self, @"Import Failed", @"Couldn't copy the backup into the backups folder; restoring anyway.");
    }
    NSString *folder = _folder;
    // only the checked packages' preference files
    NSMutableDictionary *m = [_manifest mutableCopy];
    m[@"prefs"] = [self chosenPrefs];
    NSDictionary *manifest = m;
    NSMutableArray *ids = [NSMutableArray array];
    if (!_prefsOnly) for (NSString *i in _chosen) if (!_installed[i]) [ids addObject:i];
    BOOL prefs = (_prefsOnly || _doPrefs) && [self chosenPrefs].count > 0;
    BOOL sources = !_prefsOnly && _doSources;
    BOOL prefsOnly = _prefsOnly;
    RWProgressController *p = [RWProgressController new];
    p.title = @"Restoring";
    NSString *zipName = self.zipPath.lastPathComponent;
    p.work = ^(RWLog ui, RWFinish finish) {
        NSString *logPath = [RWCore startLog:@"restore"];
        RWLog log = [RWCore loggerWritingTo:logPath ui:ui];
        log([NSString stringWithFormat:@"Backup: %@", zipName]);
        NSString *err = nil;
        if (prefsOnly) log(@"Preferences only: nothing is installed.");
        BOOL ok = [RWCore restoreFromFolder:folder manifest:manifest packages:(ids.count ? ids : nil) prefs:prefs sources:sources log:log error:&err];
        [RWCore cleanWorkDir];
        [RWCore loggerWritingTo:logPath ui:nil](ok ? @"\n✓ Done." : [NSString stringWithFormat:@"\n✗ %@", err ?: @"Failed."]);
        finish(ok, err, nil);
    };
    p.onFinish = ^(RWProgressController *vc, BOOL ok, NSString *message, NSString *path) {
        vc.title = ok ? @"Restored" : @"Restored with Problems";
        if (ok) RWRebootCountdown(vc, @"Restore Complete");
        else RWAskUserspaceReboot(vc, @"Restore Finished with Problems",
                                  [NSString stringWithFormat:@"%@\n\nNo automatic reboot, so you can read the log first. Do a userspace reboot anyway?", message ?: @""]);
    };
    _folder = nil; // the work folder is cleaned after the restore
    [self.navigationController pushViewController:p animated:YES];
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (_folder && self.isMovingFromParentViewController) {
        [NSFileManager.defaultManager removeItemAtPath:_folder error:nil];
        _folder = nil;
    }
}
@end

#pragma mark - Home

@interface RWHomeController () <UIDocumentPickerDelegate>
@end

@implementation RWHomeController {
    NSArray<RWBackupInfo *> *_backups;
    NSArray<NSString *> *_logs;
}
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Rewind17";
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(pulled) forControlEvents:UIControlEventValueChanged];
    [[NSFileManager defaultManager] createDirectoryAtPath:[RWCore backupsDir] withIntermediateDirectories:YES attributes:nil error:nil];
    [self reload];
    if (![NSFileManager.defaultManager isExecutableFileAtPath:[RWCore helperPath]] || ![RWCore jbroot].length) {
        dispatch_async(dispatch_get_main_queue(), ^{
            RWAlert(self, @"Setup Problem", [NSString stringWithFormat:@"jbroot: %@\nhelper: %@\n\nReinstall Rewind17 from Sileo if this looks wrong.",
                                             [RWCore jbroot].length ? [RWCore jbroot] : @"not found", [RWCore helperPath]]);
        });
    }
}
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)pulled { [self reload]; [self.refreshControl endRefreshing]; }
- (void)reload {
    _backups = [RWCore savedBackups];
    _logs = [RWCore savedLogs];
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return _backups.count ? 5 : 4; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if (s == 2) return MAX((NSInteger)_backups.count, 1);
    if (s == 3) return MAX((NSInteger)_logs.count, 1);
    return 1;
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    return s == 0 ? @"Back Up" : s == 1 ? @"Restore" : s == 2 ? @"Saved Backups" : s == 3 ? @"Logs" : nil;
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == 0) return @"Pick tweaks; their dependencies, preferences and your Sileo sources go into one dated .zip.";
    if (s == 1) return @"Pick a Rewind17 .zip from Files, iCloud Drive or anywhere else.";
    if (s == 2) return [NSString stringWithFormat:@"Stored in %@. Swipe a backup to share or delete it.", [RWCore backupsDir]];
    NSString *about = [NSString stringWithFormat:@"Rewind17 %@ by stefanncm\n%@ • iOS %@ • %@", RW_VERSION, [RWCore jailbreakType],
                       UIDevice.currentDevice.systemVersion, [RWCore packageArchitecture]];
    NSString *logs = [NSString stringWithFormat:@"Every backup and restore is logged to %@ as it runs, also if Rewind17 gets closed meanwhile. The 30 newest are kept.", [RWCore logsDir]];
    if (s == 3) return _backups.count ? logs : [NSString stringWithFormat:@"%@\n\n%@", logs, about];
    return about;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (ip.section == 0) {
        c.textLabel.text = @"New Backup…";
        c.imageView.image = [UIImage systemImageNamed:@"plus.circle.fill"];
    } else if (ip.section == 1) {
        c.textLabel.text = @"Choose File…";
        c.imageView.image = [UIImage systemImageNamed:@"folder"];
    } else if (ip.section == 2) {
        if (!_backups.count) {
            c.textLabel.text = @"No backups yet";
            c.textLabel.textColor = UIColor.secondaryLabelColor;
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            return c;
        }
        RWBackupInfo *b = _backups[ip.row];
        c.textLabel.text = [RWCore dateString:b.date];
        NSArray *pkgs = b.manifest[@"packages"];
        NSUInteger chosen = 0;
        for (NSDictionary *e in pkgs) if ([e isKindOfClass:NSDictionary.class] && [e[@"selected"] boolValue]) chosen++;
        c.detailTextLabel.text = b.manifest
            ? [NSString stringWithFormat:@"%lu tweaks + %lu deps • %@", (unsigned long)chosen, (unsigned long)(pkgs.count - chosen), [RWCore sizeString:b.size]]
            : [NSString stringWithFormat:@"%@ • not a Rewind17 backup", b.path.lastPathComponent];
        c.imageView.image = [UIImage systemImageNamed:@"archivebox"];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (ip.section == 3) {
        if (!_logs.count) {
            c.textLabel.text = @"No logs yet";
            c.textLabel.textColor = UIColor.secondaryLabelColor;
            c.selectionStyle = UITableViewCellSelectionStyleNone;
            return c;
        }
        NSString *path = _logs[ip.row];
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        NSString *name = path.lastPathComponent.stringByDeletingPathExtension;
        c.textLabel.text = [name hasPrefix:@"restore"] ? @"Restore" : [name hasPrefix:@"backup"] ? @"Backup" : name;
        c.detailTextLabel.text = [NSString stringWithFormat:@"%@ • %@", [RWCore dateString:attrs.fileModificationDate], [RWCore sizeString:attrs.fileSize]];
        c.imageView.image = [UIImage systemImageNamed:@"doc.text"];
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        c.textLabel.text = @"Delete All Backups";
        c.textLabel.textColor = UIColor.systemRedColor;
    }
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0) {
        [self.navigationController pushViewController:[RWPickerController new] animated:YES];
    } else if (ip.section == 1) {
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeZIP] asCopy:YES];
        picker.delegate = self;
        [self presentViewController:picker animated:YES completion:nil];
    } else if (ip.section == 2 && _backups.count) {
        RWBackupInfo *b = _backups[ip.row];
        UITableViewCell *cell = [tv cellForRowAtIndexPath:ip];
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[RWCore dateString:b.date] message:b.path.lastPathComponent preferredStyle:UIAlertControllerStyleActionSheet];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Restore…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [self openRestore:b.path importFirst:NO]; }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Share…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { RWShare(self, b.path, cell); }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) { [self confirmDelete:b]; }]];
        [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        sheet.popoverPresentationController.sourceView = cell;
        [self presentViewController:sheet animated:YES completion:nil];
    } else if (ip.section == 3 && _logs.count) {
        RWLogViewController *v = [RWLogViewController new];
        v.path = _logs[ip.row];
        [self.navigationController pushViewController:v animated:YES];
    } else if (ip.section == 4) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Delete All Backups"
            message:[NSString stringWithFormat:@"Delete all %lu backups in %@? This can't be undone.", (unsigned long)_backups.count, [RWCore backupsDir]]
            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [a addAction:[UIAlertAction actionWithTitle:@"Delete All" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
            for (RWBackupInfo *b in self->_backups) [NSFileManager.defaultManager removeItemAtPath:b.path error:nil];
            [self reload];
        }]];
        [self presentViewController:a animated:YES completion:nil];
    }
}
- (void)confirmDelete:(RWBackupInfo *)b {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Delete Backup"
        message:[NSString stringWithFormat:@"Delete the backup from %@? This can't be undone.", [RWCore dateString:b.date]]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [NSFileManager.defaultManager removeItemAtPath:b.path error:nil];
        [self reload];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == 3 && _logs.count) {
        NSString *path = _logs[ip.row];
        UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"Delete"
            handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                [NSFileManager.defaultManager removeItemAtPath:path error:nil];
                done(YES);
                [self reload];
            }];
        UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"Share"
            handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) { done(YES); RWShare(self, path, [tv cellForRowAtIndexPath:ip]); }];
        share.backgroundColor = UIColor.systemBlueColor;
        return [UISwipeActionsConfiguration configurationWithActions:@[del, share]];
    }
    if (ip.section != 2 || !_backups.count) return nil;
    RWBackupInfo *b = _backups[ip.row];
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"Delete"
        handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) { done(NO); [self confirmDelete:b]; }];
    UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"Share"
        handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) { done(YES); RWShare(self, b.path, [tv cellForRowAtIndexPath:ip]); }];
    share.backgroundColor = UIColor.systemBlueColor;
    return [UISwipeActionsConfiguration configurationWithActions:@[del, share]];
}

- (void)openRestore:(NSString *)zip importFirst:(BOOL)importFirst {
    [self.navigationController popToRootViewControllerAnimated:NO];
    RWRestoreController *r = [RWRestoreController new];
    r.zipPath = zip;
    r.importFirst = importFirst;
    r.home = self;
    [self.navigationController pushViewController:r animated:YES];
}

// A zip from the document picker or from "Open in Rewind17".
- (void)handleIncomingFile:(NSURL *)url {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSString *tmpDir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"incoming"];
    [NSFileManager.defaultManager createDirectoryAtPath:tmpDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *local = [tmpDir stringByAppendingPathComponent:url.lastPathComponent ?: @"backup.zip"];
    [NSFileManager.defaultManager removeItemAtPath:local error:nil];
    BOOL copied = [NSFileManager.defaultManager copyItemAtURL:url toURL:[NSURL fileURLWithPath:local] error:nil];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!copied) { RWAlert(self, @"Can't Open", [NSString stringWithFormat:@"Couldn't read %@.", url.lastPathComponent]); return; }
    NSDictionary *manifest = [RWCore manifestOfZip:local];
    if (!manifest) { RWAlert(self, @"Not a Backup", [NSString stringWithFormat:@"%@ isn't a Rewind17 backup.", url.lastPathComponent]); return; }

    NSNumber *unix = manifest[@"createdUnix"];
    NSString *when = [unix isKindOfClass:NSNumber.class] ? [RWCore dateString:[NSDate dateWithTimeIntervalSince1970:unix.doubleValue]] : @"unknown date";
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:url.lastPathComponent
        message:[NSString stringWithFormat:@"Backup from %@ with %lu packages. Import it into your saved backups, or restore it now and import it too?",
                 when, (unsigned long)[manifest[@"packages"] count]]
        preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Import Only" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        NSString *path = [RWCore importZip:local];
        [self reload];
        if (!path) RWAlert(self, @"Import Failed", @"Couldn't copy the backup into the backups folder.");
        else if (!path.length) RWAlert(self, @"Already Imported", @"This backup is already in your saved backups.");
        else RWAlert(self, @"Backup Imported", [NSString stringWithFormat:@"Saved as %@. Nothing was installed or changed.", path.lastPathComponent]);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Restore & Import" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [self openRestore:local importFirst:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (url) dispatch_async(dispatch_get_main_queue(), ^{ [self handleIncomingFile:url]; });
}
@end
