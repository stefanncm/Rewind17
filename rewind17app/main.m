// Rewind17: back up and restore jailbreak tweaks, their preferences and sources (RootHide).
#import <UIKit/UIKit.h>
#import "RWUI.h"
#import "RWCore.h"

@interface RWAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) RWHomeController *home;
@end

@implementation RWAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    [RWCore moveOldBackupsFolder];
    [RWCore cleanWorkDir];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.home = [RWHomeController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:self.home];
    nav.navigationBar.prefersLargeTitles = YES;
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES; // a file opened from Files arrives through application:openURL:options:
}
- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if (!url.isFileURL) return NO;
    [self.home handleIncomingFile:url];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(RWAppDelegate.class));
    }
}
