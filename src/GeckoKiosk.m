#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *kHome = @"GeckoKiosk.homepage", *kStarted = @"GeckoKiosk.didBootstrap";
static NSURL *pendingURL;
static BOOL configured = NO, firstAppearance = NO;
static IMP originalLoad = NULL, originalLayout = NULL, originalAppear = NULL, originalConnect = NULL, originalShortcut = NULL;
static NSString *defaultHomepage = @"https://google.com";

// Implemented in GeckoKioskFixes.m. Applies only to Gecko-Webpage.
extern void CGInstallImprovements(void);
extern void CGApplyFullscreen(UIViewController *controller);
extern void CGRepairRestoredTabIfNecessary(NSString *homepage);
extern void CGInstallRuntimeRecovery(void);

@interface GeckoURLContext : UIOpenURLContext @end
@implementation GeckoURLContext
- (NSURL *)URL { return pendingURL; }
@end

static NSString *homepage(void) { return [[NSUserDefaults standardUserDefaults] stringForKey:kHome] ?: defaultHomepage; }
// Allow a brief app switch for phone confirmation. Leave Reynard's own
// scene lifecycle intact. iOS may expire this request at any time.
static UIBackgroundTaskIdentifier handoff;
static NSUInteger handoffGeneration;
static void finishHandoff(NSUInteger generation) {
    if (generation != handoffGeneration || handoff == UIBackgroundTaskInvalid) return;
    UIBackgroundTaskIdentifier old = handoff;
    handoff = UIBackgroundTaskInvalid;
    [UIApplication.sharedApplication endBackgroundTask:old];
}
static void observeHandoff(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        handoff = UIBackgroundTaskInvalid;
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSURL *home = [NSURL URLWithString:homepage()];
            if (![home.host.lowercaseString isEqualToString:@"web.whatsapp.com"] ||
                ![home.scheme.lowercaseString isEqualToString:@"https"] ||
                handoff != UIBackgroundTaskInvalid) return;
            NSUInteger generation = ++handoffGeneration;
            handoff = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"Website handoff"
                expirationHandler:^{ finishHandoff(generation); }];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                dispatch_get_main_queue(), ^{ finishHandoff(generation); });
        }];
        [center addObserverForName:UIApplicationWillEnterForegroundNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            finishHandoff(handoffGeneration);
        }];
    });
}
static void alert(UIViewController *c, NSString *title, NSString *detail) {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:title message:detail preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [c presentViewController:a animated:YES completion:nil];
}
static void navigate(UIViewController *c, NSString *string) {
    NSURL *url=[NSURL URLWithString:string];
    if (!url.host || !([url.scheme isEqualToString:@"https"] || [url.scheme isEqualToString:@"http"])) {
        alert(c, @"Invalid URL", @"Enter a valid web address."); return;
    }
    UIWindowScene *scene=c.view.window.windowScene;
    id delegate=scene.delegate;
    if (!scene || ![delegate respondsToSelector:@selector(scene:openURLContexts:)]) {
        alert(c,@"Navigation unavailable",@"Please close and reopen this app.");return;
    }
    pendingURL=url;
    GeckoURLContext *ctx=class_createInstance(GeckoURLContext.class,0);
    [delegate scene:scene openURLContexts:[NSSet setWithObject:ctx]];
}
// Called only when a visible Unknown Protocol error did not recover by Back.
void CGKioskRecoverHome(UIViewController *c) {
    if (configured && c && c.view.window) navigate(c, homepage());
}

static void promptURL(UIViewController *c) {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"Website URL" message:@"Change this Gecko app's homepage." preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f){f.text=homepage();f.keyboardType=UIKeyboardTypeURL;f.placeholder=@"https://example.com";}];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Save & Open" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
        NSString *url=[a.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) url=[@"https://" stringByAppendingString:url];
        NSURL *parsed=[NSURL URLWithString:url];
        if (parsed.host.length==0) { alert(c,@"Invalid URL",@"Please enter a valid website address.");return; }
        [[NSUserDefaults standardUserDefaults] setObject:url forKey:kHome];
        navigate(c,url);
    }]];
    [c presentViewController:a animated:YES completion:nil];
}
// Reynard reads this profile preference when creating a website session.
static NSString *const modeKey = @"default.BrowsingSettings.requestDesktopWebsite";
static NSString *const desktopAction = @"com.551uk.gecko.desktop";
static NSString *const mobileAction = @"com.551uk.gecko.mobile";

static void publishModeShortcut(void) {
    BOOL desktop = [NSUserDefaults.standardUserDefaults boolForKey:modeKey];
    UIApplicationShortcutItem *action = [[UIApplicationShortcutItem alloc]
        initWithType:desktop ? mobileAction : desktopAction
        localizedTitle:desktop ? @"Mobile Mode" : @"Desktop Mode"
        localizedSubtitle:nil
        icon:[UIApplicationShortcutIcon iconWithSystemImageName:desktop ? @"iphone" : @"desktopcomputer"]
        userInfo:nil];
    // iOS combines dynamic shortcuts with the two static Info.plist actions.
    UIApplication.sharedApplication.shortcutItems = @[action];
}

// Read the same localized actions that Reynard puts on its hidden address bar.
static UIAction *findMode(UIMenu *menu, NSString *title) API_AVAILABLE(ios(14.0)) {
    for (UIMenuElement *entry in menu.children) {
        if ([entry isKindOfClass:UIAction.class] && [entry.title isEqualToString:title])
            return (UIAction *)entry;
        if ([entry isKindOfClass:UIMenu.class]) {
            UIAction *nested = findMode((UIMenu *)entry, title);
            if (nested) return nested;
        }
    }
    return nil;
}

static BOOL switchCurrentTab(UIView *view, BOOL desktop) API_AVAILABLE(ios(14.0)) {
    if ([view isKindOfClass:UIButton.class] &&
        [NSStringFromClass(view.class) hasSuffix:@".AddressBarButton"]) {
        UIButton *button = (UIButton *)view;
        NSString *toDesktop = NSLocalizedString(@"Request Desktop Website", nil);
        NSString *toMobile = NSLocalizedString(@"Request Mobile Website", nil);
        UIAction *action = findMode(button.menu, desktop ? toDesktop : toMobile);
        if (action && !(action.attributes & UIMenuElementAttributesDisabled)) {
            // Reynard computes the toggle from the old preference. Save ours afterwards.
            [button sendAction:action];
            return YES;
        }
        if (findMode(button.menu, desktop ? toMobile : toDesktop)) return YES;
    }
    for (UIView *child in view.subviews)
        if (switchCurrentTab(child, desktop)) return YES;
    return NO;
}

static NSUInteger modeRequest;
static void applyMode(UIWindow *window, BOOL desktop, NSUInteger request, int remaining) {
    if (request != modeRequest || !window) return;
    BOOL applied = NO;
    if ([UIButton instancesRespondToSelector:@selector(menu)] && [UIControl instancesRespondToSelector:@selector(sendAction:)]) applied = switchCurrentTab(window, desktop);
    if (!applied && remaining > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4),
                       dispatch_get_main_queue(), ^{
            applyMode(window, desktop, request, remaining - 1);
        });
        return;
    }
    [NSUserDefaults.standardUserDefaults setBool:desktop forKey:modeKey];
    publishModeShortcut();
    if (!applied && !window.rootViewController.presentedViewController)
        alert(window.rootViewController, @"Mode saved", @"The current page could not switch modes. Use Start New Session to open your homepage with this preference.");
}

static void performShortcut(id sceneDelegate, UIApplicationShortcutItem *item) {
    if (!item) return;
    ++modeRequest;
    UIWindow *window = nil;
    if ([sceneDelegate respondsToSelector:@selector(window)])
        window = ((UIWindow *(*)(id,SEL))objc_msgSend)(sceneDelegate,@selector(window));
    UIViewController *controller = window.rootViewController;
    if (!controller) return;
    NSString *type = item.type;
    if ([type isEqualToString:@"com.551uk.gecko.website"]) {
        promptURL(controller);
    } else if ([type isEqualToString:desktopAction] || [type isEqualToString:mobileAction]) {
        applyMode(window, [type isEqualToString:desktopAction], modeRequest, 16);
    } else if ([type isEqualToString:@"com.551uk.gecko.fresh"]) {
        // A fresh start is immediate: navigate to the configured homepage.
        // Normal launches still use Reynard's saved last-tab state.
        // Cookies and logins remain intact.
        navigate(controller, homepage());
    }
}

// When launched from the Home Screen quick-action menu while terminated,
// iOS supplies the item inside UIScene.ConnectionOptions rather than invoking
// performActionForShortcutItem on an already-running scene.
static void sceneConnect(id self, SEL cmd, UIScene *scene,
                         UISceneSession *session, UISceneConnectionOptions *options) {
    ((void (*)(id,SEL,UIScene *,UISceneSession *,UISceneConnectionOptions *))originalConnect)
        (self,cmd,scene,session,options);
    observeHandoff();
    publishModeShortcut();
    UIApplicationShortcutItem *item = options.shortcutItem;
    if (item) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.65*NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ performShortcut(self,item); });
    }
}
static void sceneShortcut(id self, SEL cmd, UIWindowScene *scene,
                          UIApplicationShortcutItem *item,
                          void (^completionHandler)(BOOL)) {
    if ([item.type hasPrefix:@"com.551uk.gecko."]) {
        performShortcut(self,item);
        if (completionHandler) completionHandler(YES);
        return;
    }
    if (originalShortcut) {
        ((void (*)(id,SEL,UIWindowScene *,UIApplicationShortcutItem *,void (^)(BOOL)))originalShortcut)
            (self,cmd,scene,item,completionHandler);
    } else if (completionHandler) {
        completionHandler(YES);
    }
}
static void fill(UIViewController *c) {
    if (configured) CGApplyFullscreen(c);
}
static void didLoad(id self,SEL _cmd) {
    CGInstallRuntimeRecovery();
    ((void(*)(id,SEL))originalLoad)(self,_cmd);
    fill(self);
    [self setNeedsStatusBarAppearanceUpdate];
}
static void didLayout(id self,SEL _cmd){((void(*)(id,SEL))originalLayout)(self,_cmd);fill(self);}
static void didAppear(id self,SEL _cmd,BOOL anim) {
    ((void(*)(id,SEL,BOOL))originalAppear)(self,_cmd,anim);fill(self);[self setNeedsStatusBarAppearanceUpdate];
    if (!firstAppearance) {
        firstAppearance=YES;
        publishModeShortcut();
        if (![[NSUserDefaults standardUserDefaults] boolForKey:kStarted]) {
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kStarted];
            navigate(self,homepage());
        }
    }
}
static BOOL statusHidden(id self,SEL s){return YES;}
static id noChild(id self,SEL s){return nil;}
static void replace(Class klass,SEL sel,IMP newer,IMP *saved) {
    Method m=class_getInstanceMethod(klass,sel);if (!m)return;
    if (saved)*saved=method_getImplementation(m);
    class_replaceMethod(klass,sel,newer,method_getTypeEncoding(m));
}
__attribute__((constructor)) static void startKiosk(void){
    @autoreleasepool {
        NSString *config=[NSBundle.mainBundle pathForResource:@"GeckoSite" ofType:@"json"];
        if (!config) return;
        NSData *data=[NSData dataWithContentsOfFile:config];if(!data)return;
        NSDictionary *json=[NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class] || ![json[@"websiteApp"] boolValue]) return;
        defaultHomepage=json[@"homepage"] ?: defaultHomepage;configured=YES;
        NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
        [d setObject:@"lastTab" forKey:@"default.HomepageSettings.openingScreen"];
        // Prevent Reynard's dynamic toolbar from reserving phantom space.
        [d setBool:NO forKey:@"default.AppearanceSettings.scrollToHideToolbarEnabled"];
        // Fix only the damaged selected session; preserve valid last tabs.
        CGRepairRestoredTabIfNecessary(homepage());
        CGInstallImprovements();
        CGInstallRuntimeRecovery();
        Class cls=NSClassFromString(@"Reynard.BrowserViewController");
        if (!cls) {
            unsigned int count=0;Class *classes=objc_copyClassList(&count);
            for (unsigned int i=0;i<count;i++) if ([NSStringFromClass(classes[i]) containsString:@"Reynard.BrowserViewController"]) {cls=classes[i];break;}
            free(classes);
        }
        if (!cls)return;

        replace(cls,@selector(viewDidLoad),(IMP)didLoad,&originalLoad);
        replace(cls,@selector(viewDidLayoutSubviews),(IMP)didLayout,&originalLayout);
        replace(cls,@selector(viewDidAppear:),(IMP)didAppear,&originalAppear);
        class_replaceMethod(cls,@selector(prefersStatusBarHidden),(IMP)statusHidden,"c@:");
        class_replaceMethod(cls,@selector(childForStatusBarHidden),(IMP)noChild,"@@:");
        Class sceneClass = NSClassFromString(@"Reynard.SceneDelegate");
        if (sceneClass) {
            replace(sceneClass,@selector(scene:willConnectToSession:options:),(IMP)sceneConnect,&originalConnect);
            SEL shortcutSelector = @selector(windowScene:performActionForShortcutItem:completionHandler:);
            Method shortcutMethod = class_getInstanceMethod(sceneClass, shortcutSelector);
            if (shortcutMethod) {
                originalShortcut = method_getImplementation(shortcutMethod);
                class_replaceMethod(sceneClass, shortcutSelector, (IMP)sceneShortcut, method_getTypeEncoding(shortcutMethod));
            } else {
                class_addMethod(sceneClass, shortcutSelector, (IMP)sceneShortcut, "v@:@@@?");
            }
        }

    }
}
