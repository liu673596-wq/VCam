#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <substrate.h>
#import "MediaManager.h"

// ============================================================================
// MARK: - 公共跨沙盒路径与全局状态
// ============================================================================

static NSString *const kVCamVideoPath = @"/tmp/vcam_active.mp4";
static NSString *const kVCamConfigPath = @"/tmp/vcam_config.plist";

static BOOL g_vcamEnabled = NO;
static CFAbsoluteTime g_lastConfigCheck = 0;
static double g_loadedVideoUpdatedAt = 0;
static UIWindow *g_overlayWindow = nil;
static UIButton *g_floatButton = nil;

static NSMutableDictionary<NSString *, NSValue *> *g_origDelegateIMPs = nil;
static NSMutableSet<NSString *> *g_hookedDelegateClasses = nil;

static void updateFloatButtonAppearance(void) {
    if (!g_floatButton) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        g_floatButton.backgroundColor = g_vcamEnabled
            ? [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9]
            : [UIColor colorWithRed:0.4 green:0.4 blue:0.4 alpha:0.9];
    });
}

static void saveVCamConfig(BOOL enabled, NSString *videoPath) {
    NSString *path = videoPath ?: kVCamVideoPath;
    double now = [[NSDate date] timeIntervalSince1970];
    NSDictionary *cfg = @{
        @"enabled": @(enabled),
        @"videoPath": path,
        @"updatedAt": @(now),
    };
    if ([cfg writeToFile:kVCamConfigPath atomically:YES]) {
        chmod([kVCamConfigPath UTF8String], 0666);
    }
    g_vcamEnabled = enabled;
    g_lastConfigCheck = CFAbsoluteTimeGetCurrent();
    updateFloatButtonAppearance();
}

static void syncVCamStateFromConfig(BOOL force) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force && (now - g_lastConfigCheck) < 0.5) {
        return;
    }
    g_lastConfigCheck = now;

    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:kVCamConfigPath];
    if (!cfg) return;

    BOOL enabled = [cfg[@"enabled"] boolValue];
    NSString *videoPath = cfg[@"videoPath"];
    if (!videoPath || videoPath.length == 0) {
        videoPath = kVCamVideoPath;
    }
    double updatedAt = [cfg[@"updatedAt"] doubleValue];

    g_vcamEnabled = enabled;
    if (enabled && [[NSFileManager defaultManager] fileExistsAtPath:videoPath]) {
        MediaManager *mgr = [MediaManager sharedManager];
        if (![mgr hasLoadedMedia] || ![mgr.currentPath isEqualToString:videoPath] ||
            (updatedAt > 0 && updatedAt != g_loadedVideoUpdatedAt)) {
            g_loadedVideoUpdatedAt = updatedAt;
            [mgr loadMediaFromURL:[NSURL fileURLWithPath:videoPath]];
        }
        if (!mgr.isRunning) {
            [mgr start];
        }
    } else if (!enabled) {
        [[MediaManager sharedManager] stop];
    }
}

// ============================================================================
// MARK: - 悬浮按钮 UI
// ============================================================================

@interface VCamFloatButton : UIButton
@property (nonatomic, assign) CGPoint initialCenter;
@end

@implementation VCamFloatButton
@end

@interface VCamOverlayWindow : UIWindow
@end

@implementation VCamOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (hitView == self || hitView == self.rootViewController.view) {
        return nil;
    }
    return hitView;
}
@end

@interface VCamPassThroughView : UIView
@end

@implementation VCamPassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (hitView == self) {
        return nil;
    }
    return hitView;
}
@end

static void setupFloatButton(void);
static void handlePanGesture(UIPanGestureRecognizer *gesture);
static void handleTapGesture(UITapGestureRecognizer *gesture);

static UIWindowScene *findActiveWindowScene(void) {
    UIWindowScene *fallback = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *ws = (UIWindowScene *)s;
            if (ws.activationState == UISceneActivationStateForegroundActive) {
                return ws;
            }
            if (!fallback && ws.activationState == UISceneActivationStateForegroundInactive) {
                fallback = ws;
            }
        }
        if (!fallback) {
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    fallback = (UIWindowScene *)s;
                    break;
                }
            }
        }
    }
    return fallback;
}

static void setupFloatButton() {
    dispatch_async(dispatch_get_main_queue(), ^{
        syncVCamStateFromConfig(YES);

        UIWindowScene *activeScene = findActiveWindowScene();
        CGRect bounds = [UIScreen mainScreen].bounds;
        if (@available(iOS 13.0, *)) {
            if (activeScene) {
                bounds = activeScene.coordinateSpace.bounds;
            }
        }

        if (g_overlayWindow && g_floatButton) {
            if (@available(iOS 13.0, *)) {
                if (activeScene && g_overlayWindow.windowScene != activeScene) {
                    g_overlayWindow.windowScene = activeScene;
                }
            }
            if (g_overlayWindow.hidden) {
                g_overlayWindow.hidden = NO;
            }
            g_overlayWindow.frame = bounds;
            updateFloatButtonAppearance();
            return;
        }

        CGFloat btnSize = 50;
        g_floatButton = [VCamFloatButton buttonWithType:UIButtonTypeSystem];
        g_floatButton.frame = CGRectMake(bounds.size.width - btnSize - 15, 100, btnSize, btnSize);
        g_floatButton.layer.cornerRadius = btnSize / 2.0;
        g_floatButton.layer.shadowColor = [UIColor blackColor].CGColor;
        g_floatButton.layer.shadowOffset = CGSizeMake(0, 2);
        g_floatButton.layer.shadowOpacity = 0.3;
        g_floatButton.layer.shadowRadius = 4;
        g_floatButton.backgroundColor = g_vcamEnabled
            ? [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9]
            : [UIColor colorWithRed:0.4 green:0.4 blue:0.4 alpha:0.9];

        [g_floatButton setTitle:@"📷" forState:UIControlStateNormal];
        g_floatButton.titleLabel.font = [UIFont systemFontOfSize:24];

        class_addMethod([g_floatButton class], @selector(handlePan:),
                        (IMP)handlePanGesture, "v@:@");
        class_addMethod([g_floatButton class], @selector(handleTap:),
                        (IMP)handleTapGesture, "v@:@");

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:g_floatButton action:@selector(handlePan:)];
        [g_floatButton addGestureRecognizer:pan];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:g_floatButton action:@selector(handleTap:)];
        [g_floatButton addGestureRecognizer:tap];

        if (@available(iOS 13.0, *)) {
            if (activeScene) {
                g_overlayWindow = [[VCamOverlayWindow alloc] initWithWindowScene:activeScene];
                g_overlayWindow.frame = bounds;
            } else {
                g_overlayWindow = [[VCamOverlayWindow alloc] initWithFrame:bounds];
            }
        } else {
            g_overlayWindow = [[VCamOverlayWindow alloc] initWithFrame:bounds];
        }

        g_overlayWindow.windowLevel = UIWindowLevelAlert + 100;
        g_overlayWindow.backgroundColor = [UIColor clearColor];
        g_overlayWindow.userInteractionEnabled = YES;

        UIViewController *rootVC = [[UIViewController alloc] init];
        VCamPassThroughView *rootView = [[VCamPassThroughView alloc] initWithFrame:bounds];
        rootView.backgroundColor = [UIColor clearColor];
        rootView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        rootVC.view = rootView;
        [rootVC.view addSubview:g_floatButton];
        g_overlayWindow.rootViewController = rootVC;
        g_overlayWindow.hidden = NO;
    });
}

static void handlePanGesture(UIPanGestureRecognizer *gesture) {
    UIView *btn = gesture.view;
    CGPoint translation = [gesture translationInView:btn.superview];
    btn.center = CGPointMake(btn.center.x + translation.x, btn.center.y + translation.y);
    [gesture setTranslation:CGPointZero inView:btn.superview];

    if (gesture.state == UIGestureRecognizerStateEnded) {
        CGRect bounds = btn.superview ? btn.superview.bounds : [UIScreen mainScreen].bounds;
        CGFloat x = btn.center.x < bounds.size.width / 2 ? 35 : bounds.size.width - 35;
        [UIView animateWithDuration:0.2 animations:^{
            btn.center = CGPointMake(x, btn.center.y);
        }];
    }
}

static UIViewController *findTopViewController(void) {
    UIViewController *topVC = nil;
    UIWindowScene *activeScene = findActiveWindowScene();
    if (@available(iOS 13.0, *)) {
        if (activeScene) {
            for (UIWindow *w in activeScene.windows) {
                if (w == g_overlayWindow) continue;
                if (w.isKeyWindow && w.rootViewController) {
                    topVC = w.rootViewController;
                    break;
                }
            }
            if (!topVC) {
                for (UIWindow *w in activeScene.windows) {
                    if (w == g_overlayWindow) continue;
                    if (!w.hidden && w.rootViewController) {
                        topVC = w.rootViewController;
                        break;
                    }
                }
            }
        }
    }
    if (!topVC) {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if (w == g_overlayWindow) continue;
            if (!w.hidden && w.rootViewController) {
                topVC = w.rootViewController;
                break;
            }
        }
    }
    while (topVC && topVC.presentedViewController) {
        topVC = topVC.presentedViewController;
    }
    return topVC;
}

@interface VCamImagePickerControllerDelegate : NSObject <UINavigationControllerDelegate, UIImagePickerControllerDelegate>
@end

@implementation VCamImagePickerControllerDelegate

- (void)imagePickerController:(UIImagePickerController *)picker
        didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    [picker dismissViewControllerAnimated:YES completion:nil];

    NSURL *url = info[UIImagePickerControllerMediaURL];
    if (!url) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *destURL = [NSURL fileURLWithPath:kVCamVideoPath];
    [fm removeItemAtURL:destURL error:nil];

    NSError *copyError = nil;
    if ([fm copyItemAtURL:url toURL:destURL error:&copyError]) {
        chmod([kVCamVideoPath UTF8String], 0666);
        g_loadedVideoUpdatedAt = 0;
        [[MediaManager sharedManager] loadMediaFromURL:destURL];
        [[MediaManager sharedManager] start];
        saveVCamConfig(YES, kVCamVideoPath);
    } else {
        [[MediaManager sharedManager] loadMediaFromURL:url];
        [[MediaManager sharedManager] start];
        saveVCamConfig(YES, url.path);
    }
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

@end

static VCamImagePickerControllerDelegate *g_pickerDelegate = nil;

static void handleTapGesture(UITapGestureRecognizer *gesture) {
    syncVCamStateFromConfig(YES);
    updateFloatButtonAppearance();

    UIViewController *topVC = findTopViewController();
    if (!topVC) return;

    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"VCam"
        message:g_vcamEnabled ? @"虚拟相机已启用" : @"虚拟相机已关闭"
        preferredStyle:UIAlertControllerStyleActionSheet];

    [alert addAction:[UIAlertAction actionWithTitle:@"选择视频"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {

        if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeSavedPhotosAlbum]) {
            return;
        }
        UIImagePickerController *picker = [[UIImagePickerController alloc] init];
        picker.sourceType = UIImagePickerControllerSourceTypeSavedPhotosAlbum;
        picker.mediaTypes = @[@"public.movie"];
        picker.delegate = g_pickerDelegate;
        [topVC presentViewController:picker animated:YES completion:nil];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:g_vcamEnabled ? @"关闭虚拟相机" : @"开启虚拟相机"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        BOOL newState = !g_vcamEnabled;
        saveVCamConfig(newState, kVCamVideoPath);
        if (newState) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:kVCamVideoPath]) {
                [[MediaManager sharedManager] loadMediaFromURL:[NSURL fileURLWithPath:kVCamVideoPath]];
            }
            [[MediaManager sharedManager] start];
        } else {
            [[MediaManager sharedManager] stop];
        }
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = gesture.view;
        alert.popoverPresentationController.sourceRect = gesture.view.bounds;
    }

    [topVC presentViewController:alert animated:YES completion:nil];
}

// ============================================================================
// MARK: - 动态 Hook AVCaptureVideoDataOutputSampleBufferDelegate
// ============================================================================

typedef void (*VCamDidOutputIMP)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *);

static VCamDidOutputIMP vcam_findOrigIMP(Class cls) {
    while (cls) {
        NSValue *val = g_origDelegateIMPs[NSStringFromClass(cls)];
        if (val) {
            return (VCamDidOutputIMP)[val pointerValue];
        }
        cls = class_getSuperclass(cls);
    }
    return NULL;
}

static void vcam_didOutputSampleBuffer(id self,
                                       SEL _cmd,
                                       AVCaptureOutput *output,
                                       CMSampleBufferRef sampleBuffer,
                                       AVCaptureConnection *connection) {
    VCamDidOutputIMP origIMP = vcam_findOrigIMP([self class]);
    if (!origIMP) return;

    syncVCamStateFromConfig(NO);

    if (g_vcamEnabled) {
        MediaManager *mgr = [MediaManager sharedManager];
        if (![mgr hasLoadedMedia] && [[NSFileManager defaultManager] fileExistsAtPath:kVCamVideoPath]) {
            [mgr loadMediaFromURL:[NSURL fileURLWithPath:kVCamVideoPath]];
        }
        if ([mgr hasLoadedMedia]) {
            CMSampleBufferRef fakeFrame = [mgr nextVideoFrameMatchingSampleBuffer:sampleBuffer];
            if (fakeFrame) {
                origIMP(self, _cmd, output, fakeFrame, connection);
                CFRelease(fakeFrame);
                return;
            }
        }
    }

    origIMP(self, _cmd, output, sampleBuffer, connection);
}

static Class vcam_findDefiningClass(Class cls, SEL sel) {
    while (cls) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        BOOL found = NO;
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) {
                found = YES;
                break;
            }
        }
        if (methods) free(methods);
        if (found) return cls;
        cls = class_getSuperclass(cls);
    }
    return nil;
}

static void vcam_hookSampleBufferDelegate(id delegate) {
    if (!delegate) return;
    SEL sel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    Class ownerCls = vcam_findDefiningClass([delegate class], sel);
    if (!ownerCls) return;

    NSString *clsName = NSStringFromClass(ownerCls);
    @synchronized (g_hookedDelegateClasses) {
        if ([g_hookedDelegateClasses containsObject:clsName]) {
            return;
        }
        [g_hookedDelegateClasses addObject:clsName];

        IMP origIMP = NULL;
        MSHookMessageEx(ownerCls, sel, (IMP)vcam_didOutputSampleBuffer, &origIMP);
        if (origIMP) {
            g_origDelegateIMPs[clsName] = [NSValue valueWithPointer:(void *)origIMP];
        }
    }
}

%group VCamHooks

%hook AVCaptureVideoDataOutput
- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue {
    vcam_hookSampleBufferDelegate(delegate);
    %orig;
}
%end

%end // VCamHooks group

// ============================================================================
// MARK: - Constructor
// ============================================================================

%ctor {
    @autoreleasepool {
        g_origDelegateIMPs = [NSMutableDictionary dictionary];
        g_hookedDelegateClasses = [NSMutableSet set];
        g_pickerDelegate = [[VCamImagePickerControllerDelegate alloc] init];

        syncVCamStateFromConfig(YES);

        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (![bundleID isEqualToString:@"com.apple.springboard"]) {
            %init(VCamHooks);
        }

        if (@available(iOS 13.0, *)) {
            [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                setupFloatButton();
            }];
        }

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            setupFloatButton();
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                setupFloatButton();
            });

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                setupFloatButton();
            });
    }
}
