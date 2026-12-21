#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <errno.h>
#import <string.h>
#import <unistd.h>
#import <substrate.h>
#import "MediaManager.h"

// ============================================================================
// MARK: - 公共跨沙盒路径与全局状态
// ============================================================================

static NSString *const kVCamVideoPath = @"/var/mobile/Media/DCIM/vcam_active.mp4";
static NSString *const kVCamConfigPath = @"/var/mobile/Media/DCIM/vcam_config.plist";
static NSString *const kVCamFallbackVideoPath = @"/tmp/vcam_active.mp4";
static NSString *const kVCamFallbackConfigPath = @"/tmp/vcam_config.plist";

static BOOL g_vcamEnabled = NO;
static CFAbsoluteTime g_lastConfigCheck = 0;
static double g_loadedVideoUpdatedAt = 0;
static NSString *g_activeVideoPath = nil;
static BOOL g_loggedMissingPrimaryCfg = NO;
static BOOL g_loggedMissingFallbackCfg = NO;
static UIWindow *g_overlayWindow = nil;
static UIButton *g_floatButton = nil;

static NSMutableDictionary<NSString *, NSValue *> *g_origDelegateIMPs = nil;
static NSMutableSet<NSString *> *g_hookedDelegateClasses = nil;
static NSHashTable *g_previewLayers = nil;
static NSString *g_lastLogMsg = nil;
static CFAbsoluteTime g_lastFrameLogTime = 0;

static NSString *vcam_bundleID(void) {
    return [[NSBundle mainBundle] bundleIdentifier] ?: @"unknown";
}

static void vcam_log(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    if (g_lastLogMsg && [g_lastLogMsg isEqualToString:msg]) {
        return;
    }
    g_lastLogMsg = msg;
    NSLog(@"[VCam-Inject][%@] %@", vcam_bundleID(), msg);
}

static void updateAllPreviewLayers(void);

static void updateFloatButtonAppearance(void) {
    if (!g_floatButton) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        g_floatButton.backgroundColor = g_vcamEnabled
            ? [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9]
            : [UIColor colorWithRed:0.4 green:0.4 blue:0.4 alpha:0.9];
    });
}

static BOOL vcam_writeConfigDict(NSDictionary *cfg, NSString *targetPath) {
    NSError *plistErr = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:cfg
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:&plistErr];
    if (!data || plistErr) {
        NSLog(@"[VCam-Inject][%@] serialize config failed domain=%@ code=%ld desc=%@",
              vcam_bundleID(), plistErr.domain, (long)plistErr.code, plistErr.localizedDescription);
        return NO;
    }

    NSError *writeErr = nil;
    errno = 0;
    BOOL ok = [data writeToFile:targetPath options:NSDataWritingAtomic error:&writeErr];
    if (ok) {
        chmod([targetPath UTF8String], 0666);
        return YES;
    } else {
        int savedErrno = errno;
        NSLog(@"[VCam-Inject][%@] write config to %@ failed domain=%@ code=%ld errno=%d (%s) desc=%@",
              vcam_bundleID(), targetPath, writeErr.domain, (long)writeErr.code,
              savedErrno, strerror(savedErrno), writeErr.localizedDescription);
        return NO;
    }
}

static void saveVCamConfig(BOOL enabled, NSString *videoPath) {
    NSString *path = videoPath ?: (g_activeVideoPath ?: kVCamVideoPath);
    double now = [[NSDate date] timeIntervalSince1970];
    NSDictionary *cfg = @{
        @"enabled": @(enabled),
        @"videoPath": path,
        @"updatedAt": @(now),
    };

    vcam_writeConfigDict(cfg, kVCamConfigPath);
    vcam_writeConfigDict(cfg, kVCamFallbackConfigPath);

    g_vcamEnabled = enabled;
    g_activeVideoPath = path;
    g_loadedVideoUpdatedAt = now;
    g_lastConfigCheck = CFAbsoluteTimeGetCurrent();
    vcam_log(@"saveConfig enabled=%d path=%@", enabled, path);
    updateFloatButtonAppearance();
    updateAllPreviewLayers();
}

static NSDictionary *vcam_readConfigDict(NSString *path, BOOL *loggedMissingFlag) {
    NSError *readErr = nil;
    errno = 0;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readErr];
    if (!data || readErr) {
        int savedErrno = errno;
        BOOL isNotFound = (readErr.code == NSFileReadNoSuchFileError || savedErrno == ENOENT);
        if (!isNotFound) {
            NSLog(@"[VCam-Inject][%@] read config %@ failed domain=%@ code=%ld errno=%d (%s) desc=%@",
                  vcam_bundleID(), path, readErr.domain, (long)readErr.code,
                  savedErrno, strerror(savedErrno), readErr.localizedDescription);
        } else if (loggedMissingFlag && !(*loggedMissingFlag)) {
            *loggedMissingFlag = YES;
            NSLog(@"[VCam-Inject][%@] read config %@ not found domain=%@ code=%ld errno=%d (%s)",
                  vcam_bundleID(), path, readErr.domain, (long)readErr.code,
                  savedErrno, strerror(savedErrno));
        }
        return nil;
    }

    NSError *plistErr = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:data
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:&plistErr];
    if (![obj isKindOfClass:[NSDictionary class]] || plistErr) {
        NSLog(@"[VCam-Inject][%@] parse config %@ failed domain=%@ code=%ld desc=%@",
              vcam_bundleID(), path, plistErr.domain, (long)plistErr.code, plistErr.localizedDescription);
        return nil;
    }
    return (NSDictionary *)obj;
}

static NSString *vcam_resolveReadableVideoPath(NSString *preferredPath) {
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (preferredPath && preferredPath.length > 0) {
        [candidates addObject:preferredPath];
    }
    if (![candidates containsObject:kVCamVideoPath]) {
        [candidates addObject:kVCamVideoPath];
    }
    if (![candidates containsObject:kVCamFallbackVideoPath]) {
        [candidates addObject:kVCamFallbackVideoPath];
    }

    for (NSString *cand in candidates) {
        errno = 0;
        if (access([cand UTF8String], R_OK) == 0) {
            return cand;
        } else {
            int savedErrno = errno;
            if (savedErrno != ENOENT) {
                NSLog(@"[VCam-Inject][%@] video path unreadable %@ errno=%d (%s)",
                      vcam_bundleID(), cand, savedErrno, strerror(savedErrno));
            }
        }
    }
    return nil;
}

static void syncVCamStateFromConfig(BOOL force) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force && (now - g_lastConfigCheck) < 0.5) {
        return;
    }
    g_lastConfigCheck = now;

    NSDictionary *cfg = vcam_readConfigDict(kVCamConfigPath, &g_loggedMissingPrimaryCfg);
    if (!cfg) {
        cfg = vcam_readConfigDict(kVCamFallbackConfigPath, &g_loggedMissingFallbackCfg);
    }
    if (!cfg) return;

    BOOL prevEnabled = g_vcamEnabled;
    double prevUpdated = g_loadedVideoUpdatedAt;
    NSString *prevPath = g_activeVideoPath;

    BOOL enabled = [cfg[@"enabled"] boolValue];
    NSString *cfgVideoPath = cfg[@"videoPath"];
    if (!cfgVideoPath || cfgVideoPath.length == 0) {
        cfgVideoPath = kVCamVideoPath;
    }
    double updatedAt = [cfg[@"updatedAt"] doubleValue];

    g_vcamEnabled = enabled;
    if (enabled) {
        NSString *readablePath = vcam_resolveReadableVideoPath(cfgVideoPath);
        if (readablePath) {
            g_activeVideoPath = readablePath;
            VCamMediaManager *mgr = [VCamMediaManager sharedManager];
            if (![mgr hasLoadedMedia] || ![mgr.currentPath isEqualToString:readablePath] ||
                (updatedAt > 0 && updatedAt != g_loadedVideoUpdatedAt)) {
                g_loadedVideoUpdatedAt = updatedAt;
                [mgr loadMediaFromURL:[NSURL fileURLWithPath:readablePath]];
                vcam_log(@"loaded video %@ hasLoaded=%d", readablePath, [mgr hasLoadedMedia]);
            }
            if (!mgr.isRunning) {
                [mgr start];
            }
        } else {
            vcam_log(@"enabled=1 but no readable video found (preferred=%@)", cfgVideoPath);
        }
    } else {
        [[VCamMediaManager sharedManager] stop];
    }

    if (prevEnabled != g_vcamEnabled ||
        prevUpdated != g_loadedVideoUpdatedAt ||
        (prevPath != g_activeVideoPath && ![prevPath isEqualToString:g_activeVideoPath])) {
        updateFloatButtonAppearance();
        updateAllPreviewLayers();
    }
}

// ============================================================================
// MARK: - PreviewLayer 实时循环视频替换
// ============================================================================

static const void *kVCamPlayerLayerKey = &kVCamPlayerLayerKey;
static const void *kVCamPlayerKey = &kVCamPlayerKey;
static const void *kVCamLooperKey = &kVCamLooperKey;
static const void *kVCamPlayerVersionKey = &kVCamPlayerVersionKey;
static const void *kVCamPlayerPathKey = &kVCamPlayerPathKey;

static void syncSinglePreviewLayer(AVCaptureVideoPreviewLayer *layer) {
    if (!layer) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVPlayerLayer *pLayer = objc_getAssociatedObject(layer, kVCamPlayerLayerKey);
        NSString *videoPath = g_activeVideoPath ?: vcam_resolveReadableVideoPath(kVCamVideoPath);
        BOOL readable = (videoPath && access([videoPath UTF8String], R_OK) == 0);
        BOOL shouldShow = g_vcamEnabled && readable;

        if (!shouldShow) {
            if (pLayer) {
                pLayer.hidden = YES;
                AVQueuePlayer *player = objc_getAssociatedObject(layer, kVCamPlayerKey);
                if (player) [player pause];
            }
            return;
        }

        double currentVer = g_loadedVideoUpdatedAt;
        NSNumber *savedVer = objc_getAssociatedObject(layer, kVCamPlayerVersionKey);
        NSString *savedPath = objc_getAssociatedObject(layer, kVCamPlayerPathKey);
        BOOL needReload = (!pLayer ||
                           !savedVer ||
                           fabs([savedVer doubleValue] - currentVer) > 0.001 ||
                           ![savedPath isEqualToString:videoPath]);

        if (needReload) {
            if (pLayer) {
                [pLayer removeFromSuperlayer];
            }
            AVQueuePlayer *oldPlayer = objc_getAssociatedObject(layer, kVCamPlayerKey);
            if (oldPlayer) [oldPlayer pause];

            NSURL *videoURL = [NSURL fileURLWithPath:videoPath];
            AVPlayerItem *item = [AVPlayerItem playerItemWithURL:videoURL];
            AVQueuePlayer *player = [AVQueuePlayer queuePlayerWithItems:@[]];
            player.muted = YES;
            AVPlayerLooper *looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:item];

            pLayer = [AVPlayerLayer playerLayerWithPlayer:player];
            pLayer.videoGravity = layer.videoGravity ?: AVLayerVideoGravityResizeAspectFill;
            pLayer.frame = layer.bounds;
            pLayer.zPosition = 9999;
            pLayer.hidden = NO;
            [layer addSublayer:pLayer];

            objc_setAssociatedObject(layer, kVCamPlayerLayerKey, pLayer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(layer, kVCamPlayerKey, player, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(layer, kVCamLooperKey, looper, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(layer, kVCamPlayerVersionKey, @(currentVer), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(layer, kVCamPlayerPathKey, videoPath, OBJC_ASSOCIATION_COPY_NONATOMIC);

            [player play];
            vcam_log(@"previewLayer attached path=%@ bounds=%.0fx%.0f",
                     videoPath, layer.bounds.size.width, layer.bounds.size.height);
        } else {
            pLayer.frame = layer.bounds;
            pLayer.videoGravity = layer.videoGravity ?: AVLayerVideoGravityResizeAspectFill;
            pLayer.hidden = NO;
            AVQueuePlayer *player = objc_getAssociatedObject(layer, kVCamPlayerKey);
            if (player && player.rate == 0) {
                [player play];
            }
        }
    });
}

static void updateAllPreviewLayers(void) {
    if (!g_previewLayers) return;
    NSArray *layers = nil;
    @synchronized (g_previewLayers) {
        layers = [g_previewLayers allObjects];
    }
    for (AVCaptureVideoPreviewLayer *layer in layers) {
        syncSinglePreviewLayer(layer);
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

static BOOL vcam_isGUIApplicationProcess(void) {
    NSString *bundleID = vcam_bundleID();
    if ([bundleID isEqualToString:@"com.apple.springboard"]) {
        return YES;
    }
    NSString *pkgType = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundlePackageType"];
    if (![pkgType isEqualToString:@"APPL"]) {
        return NO;
    }
    return YES;
}

static void setupFloatButton() {
    if (!vcam_isGUIApplicationProcess()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIApplication *app = [UIApplication sharedApplication];
            if (!app) return;

            syncVCamStateFromConfig(YES);

            UIWindowScene *activeScene = findActiveWindowScene();
            if (!activeScene && app.windows.count == 0) {
                return;
            }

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
        } @catch (NSException *ex) {
            NSLog(@"[VCam-Inject][%@] setupFloatButton exception: %@", vcam_bundleID(), ex);
        }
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
    NSURL *primaryURL = [NSURL fileURLWithPath:kVCamVideoPath];
    NSURL *fallbackURL = [NSURL fileURLWithPath:kVCamFallbackVideoPath];

    NSString *chosenPath = nil;
    [fm removeItemAtURL:primaryURL error:nil];
    NSError *copyError = nil;
    errno = 0;
    if ([fm copyItemAtURL:url toURL:primaryURL error:&copyError]) {
        chmod([kVCamVideoPath UTF8String], 0666);
        chosenPath = kVCamVideoPath;

        // 顺手镜像一份到 /tmp 备用路径
        [fm removeItemAtURL:fallbackURL error:nil];
        if ([fm copyItemAtURL:primaryURL toURL:fallbackURL error:nil]) {
            chmod([kVCamFallbackVideoPath UTF8String], 0666);
        }
    } else {
        int savedErrno = errno;
        NSLog(@"[VCam-Inject][%@] copy video to %@ failed domain=%@ code=%ld errno=%d (%s) desc=%@",
              vcam_bundleID(), kVCamVideoPath, copyError.domain, (long)copyError.code,
              savedErrno, strerror(savedErrno), copyError.localizedDescription);

        [fm removeItemAtURL:fallbackURL error:nil];
        NSError *fbErr = nil;
        errno = 0;
        if ([fm copyItemAtURL:url toURL:fallbackURL error:&fbErr]) {
            chmod([kVCamFallbackVideoPath UTF8String], 0666);
            chosenPath = kVCamFallbackVideoPath;
        } else {
            int fbErrno = errno;
            NSLog(@"[VCam-Inject][%@] copy video to fallback %@ failed domain=%@ code=%ld errno=%d (%s) desc=%@",
                  vcam_bundleID(), kVCamFallbackVideoPath, fbErr.domain, (long)fbErr.code,
                  fbErrno, strerror(fbErrno), fbErr.localizedDescription);
            chosenPath = url.path;
        }
    }

    g_activeVideoPath = chosenPath;
    [[VCamMediaManager sharedManager] loadMediaFromURL:[NSURL fileURLWithPath:chosenPath]];
    [[VCamMediaManager sharedManager] start];
    saveVCamConfig(YES, chosenPath);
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
        NSString *targetPath = g_activeVideoPath ?: vcam_resolveReadableVideoPath(kVCamVideoPath);
        if (newState && targetPath) {
            g_activeVideoPath = targetPath;
            [[VCamMediaManager sharedManager] loadMediaFromURL:[NSURL fileURLWithPath:targetPath]];
            [[VCamMediaManager sharedManager] start];
        } else if (!newState) {
            [[VCamMediaManager sharedManager] stop];
        }
        saveVCamConfig(newState, targetPath ?: kVCamVideoPath);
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

    BOOL replaced = NO;
    if (g_vcamEnabled) {
        VCamMediaManager *mgr = [VCamMediaManager sharedManager];
        NSString *videoPath = g_activeVideoPath ?: vcam_resolveReadableVideoPath(kVCamVideoPath);
        if (![mgr hasLoadedMedia] && videoPath) {
            g_activeVideoPath = videoPath;
            [mgr loadMediaFromURL:[NSURL fileURLWithPath:videoPath]];
        }
        if ([mgr hasLoadedMedia]) {
            CMSampleBufferRef fakeFrame = [mgr nextVideoFrameMatchingSampleBuffer:sampleBuffer];
            if (fakeFrame) {
                origIMP(self, _cmd, output, fakeFrame, connection);
                CFRelease(fakeFrame);
                replaced = YES;
            }
        }
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - g_lastFrameLogTime > 3.0) {
        g_lastFrameLogTime = now;
        vcam_log(@"didOutput cls=%@ enabled=%d replaced=%d path=%@",
                 NSStringFromClass([self class]), g_vcamEnabled, replaced, g_activeVideoPath ?: @"(nil)");
    }

    if (!replaced) {
        origIMP(self, _cmd, output, sampleBuffer, connection);
    }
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
            vcam_log(@"hooked delegate class=%@", clsName);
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

%hook AVCaptureVideoPreviewLayer
- (void)setSession:(AVCaptureSession *)session {
    %orig;
    if (g_previewLayers) {
        @synchronized (g_previewLayers) {
            [g_previewLayers addObject:self];
        }
    }
    syncVCamStateFromConfig(NO);
    syncSinglePreviewLayer(self);
}

- (void)layoutSublayers {
    %orig;
    if (g_previewLayers) {
        @synchronized (g_previewLayers) {
            [g_previewLayers addObject:self];
        }
    }
    syncVCamStateFromConfig(NO);
    syncSinglePreviewLayer(self);
}
%end

%end // VCamHooks group

// ============================================================================
// MARK: - Constructor
// ============================================================================

%ctor {
    @autoreleasepool {
        NSString *bundleID = vcam_bundleID();
        NSLog(@"[VCam-Inject][%@] ctor loaded pid=%d", bundleID, getpid());

        g_origDelegateIMPs = [NSMutableDictionary dictionary];
        g_hookedDelegateClasses = [NSMutableSet set];
        g_previewLayers = [NSHashTable weakObjectsHashTable];
        g_pickerDelegate = [[VCamImagePickerControllerDelegate alloc] init];

        syncVCamStateFromConfig(YES);

        if (![bundleID isEqualToString:@"com.apple.springboard"]) {
            %init(VCamHooks);
        }

        if (vcam_isGUIApplicationProcess()) {
            if (@available(iOS 13.0, *)) {
                [[NSNotificationCenter defaultCenter] addObserverForName:UISceneDidActivateNotification
                                                                  object:nil
                                                                   queue:[NSOperationQueue mainQueue]
                                                              usingBlock:^(NSNotification *note) {
                    setupFloatButton();
                    updateAllPreviewLayers();
                }];
            }

            [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                setupFloatButton();
                updateAllPreviewLayers();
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
}
