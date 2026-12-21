#import "MediaManager.h"
#import <CoreImage/CoreImage.h>
#import <errno.h>
#import <string.h>
#import <unistd.h>

@interface VCamMediaManager ()
@property (nonatomic, assign) CMTime startTime;
@property (nonatomic, assign) int64_t frameIndex;
@end

@implementation VCamMediaManager

+ (instancetype)sharedManager {
    static VCamMediaManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCamMediaManager alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _mode = VCamModeBlack;
        _loopPlayback = YES;
        _isRunning = NO;
        _currentPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
        _videoSize = CGSizeMake(1920, 1080);
        _startTime = kCMTimeZero;
        _frameIndex = 0;
    }
    return self;
}

static OSType vcam_normalizePixelFormat(OSType fmt) {
    if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
        fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        fmt == kCVPixelFormatType_32BGRA) {
        return fmt;
    }
    return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

#pragma mark - Media Loading

- (BOOL)hasLoadedMedia {
    @synchronized (self) {
        return (self.currentAsset != nil && self.mode == VCamModeVideo);
    }
}

- (void)loadMediaFromURL:(NSURL *)url {
    if (!url) return;
    @synchronized (self) {
        const char *cpath = url.path.UTF8String;
        if (!cpath || access(cpath, R_OK) != 0) {
            NSLog(@"[VCam-Inject] loadMediaFromURL access R_OK failed path=%@ errno=%d (%s)",
                  url.path, errno, strerror(errno));
            return;
        }

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        if (!asset) {
            NSLog(@"[VCam-Inject] loadMediaFromURL AVURLAsset nil path=%@", url.path);
            return;
        }

        NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
        if (tracks.count == 0) {
            NSLog(@"[VCam-Inject] loadMediaFromURL no video tracks path=%@ playable=%d",
                  url.path, asset.playable);
            return;
        }

        self.currentAsset = asset;
        self.currentPath = url.path;
        self.videoDuration = asset.duration;

        AVAssetTrack *track = tracks.firstObject;
        CGSize size = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
        size.width = fabs(size.width);
        size.height = fabs(size.height);
        if (size.width > 0 && size.height > 0) {
            self.videoSize = size;
        }

        self.mode = VCamModeVideo;
        NSLog(@"[VCam-Inject] loadMediaFromURL ok path=%@ size=%.0fx%.0f",
              url.path, self.videoSize.width, self.videoSize.height);
        [self resetReadersWithPixelFormat:self.currentPixelFormat];
    }
}

- (void)resetReaders {
    @synchronized (self) {
        [self resetReadersWithPixelFormat:self.currentPixelFormat];
    }
}

- (void)resetReadersWithPixelFormat:(OSType)pixelFormat {
    @synchronized (self) {
        OSType targetFmt = vcam_normalizePixelFormat(pixelFormat);
        self.currentPixelFormat = targetFmt;

        if (self.videoReader) {
            [self.videoReader cancelReading];
            self.videoReader = nil;
            self.videoOutput = nil;
        }
        if (self.audioReader) {
            [self.audioReader cancelReading];
            self.audioReader = nil;
            self.audioOutput = nil;
        }

        if (!self.currentAsset) return;

        NSError *error = nil;
        AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:self.currentAsset error:&error];
        if (!reader || error) {
            NSLog(@"[VCam-Inject] AVAssetReader init failed domain=%@ code=%ld desc=%@",
                  error.domain, (long)error.code, error.localizedDescription);
            return;
        }

        NSArray<AVAssetTrack *> *videoTracks = [self.currentAsset tracksWithMediaType:AVMediaTypeVideo];
        if (videoTracks.count > 0) {
            NSDictionary *settings = @{
                (NSString *)kCVPixelBufferPixelFormatTypeKey: @(targetFmt),
                (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
            };
            AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:videoTracks.firstObject
                                                                                          outputSettings:settings];
            output.alwaysCopiesSampleData = NO;
            if ([reader canAddOutput:output]) {
                [reader addOutput:output];
                if ([reader startReading]) {
                    self.videoReader = reader;
                    self.videoOutput = output;
                } else {
                    NSLog(@"[VCam-Inject] AVAssetReader startReading failed status=%ld err=%@",
                          (long)reader.status, reader.error);
                }
            }
        }

        NSError *audioError = nil;
        AVAssetReader *aReader = [AVAssetReader assetReaderWithAsset:self.currentAsset error:&audioError];
        NSArray<AVAssetTrack *> *audioTracks = [self.currentAsset tracksWithMediaType:AVMediaTypeAudio];
        if (aReader && !audioError && audioTracks.count > 0) {
            NSDictionary *settings = @{
                AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @(44100),
                AVNumberOfChannelsKey: @(1),
                AVLinearPCMBitDepthKey: @(16),
                AVLinearPCMIsFloatKey: @(NO),
                AVLinearPCMIsBigEndianKey: @(NO),
            };
            AVAssetReaderTrackOutput *aOutput = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:audioTracks.firstObject
                                                                                           outputSettings:settings];
            aOutput.alwaysCopiesSampleData = NO;
            if ([aReader canAddOutput:aOutput]) {
                [aReader addOutput:aOutput];
                if ([aReader startReading]) {
                    self.audioReader = aReader;
                    self.audioOutput = aOutput;
                }
            }
        }
    }
}

#pragma mark - Frame Generation

- (CMSampleBufferRef)nextVideoFrame {
    return [self nextVideoFrameMatchingSampleBuffer:NULL];
}

- (CMSampleBufferRef)nextVideoFrameMatchingSampleBuffer:(CMSampleBufferRef)originalBuffer {
    @synchronized (self) {
        if (self.mode != VCamModeVideo || !self.currentAsset) {
            return NULL;
        }

        OSType desiredFmt = self.currentPixelFormat;
        if (originalBuffer) {
            CVImageBufferRef origPB = CMSampleBufferGetImageBuffer(originalBuffer);
            if (origPB) {
                desiredFmt = vcam_normalizePixelFormat(CVPixelBufferGetPixelFormatType(origPB));
            }
        }

        if (!self.videoOutput || desiredFmt != self.currentPixelFormat ||
            self.videoReader.status != AVAssetReaderStatusReading) {
            [self resetReadersWithPixelFormat:desiredFmt];
        }

        if (!self.videoOutput) return NULL;

        CMSampleBufferRef sample = [self.videoOutput copyNextSampleBuffer];
        if (!sample && self.videoReader.status == AVAssetReaderStatusFailed) {
            static CFAbsoluteTime lastFailLog = 0;
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - lastFailLog > 3.0) {
                lastFailLog = now;
                NSLog(@"[VCam-Inject] copyNextSampleBuffer failed status=%ld err=%@",
                      (long)self.videoReader.status, self.videoReader.error);
            }
        }
        if (!sample && self.loopPlayback) {
            [self resetReadersWithPixelFormat:desiredFmt];
            if (self.videoOutput) {
                sample = [self.videoOutput copyNextSampleBuffer];
            }
        }
        if (!sample) return NULL;

        CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sample);
        if (!imgBuf) {
            CFRelease(sample);
            return NULL;
        }

        CMSampleTimingInfo timing;
        if (originalBuffer && CMSampleBufferGetSampleTimingInfo(originalBuffer, 0, &timing) == noErr) {
            // Preserve exact original capture timing info (PTS, DTS, duration)
        } else {
            CMTime now = CMTimeMakeWithSeconds(CACurrentMediaTime(), 1000000);
            timing.duration = CMTimeMake(1, 30);
            timing.presentationTimeStamp = now;
            timing.decodeTimeStamp = kCMTimeInvalid;
        }

        CMVideoFormatDescriptionRef formatDesc = NULL;
        OSStatus descStatus = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, imgBuf, &formatDesc);
        if (descStatus != noErr || !formatDesc) {
            CFRelease(sample);
            return NULL;
        }

        CMSampleBufferRef outBuffer = NULL;
        OSStatus sbStatus = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault,
                                                               imgBuf,
                                                               YES,
                                                               NULL, NULL,
                                                               formatDesc,
                                                               &timing,
                                                               &outBuffer);
        CFRelease(formatDesc);
        CFRelease(sample);

        if (sbStatus != noErr || !outBuffer) {
            if (outBuffer) CFRelease(outBuffer);
            return NULL;
        }
        return outBuffer;
    }
}

- (CMSampleBufferRef)nextAudioFrame {
    @synchronized (self) {
        if (!self.audioOutput) return NULL;
        return [self.audioOutput copyNextSampleBuffer];
    }
}

#pragma mark - Black Frame

- (CMSampleBufferRef)generateBlackFrameWithSize:(CGSize)size presentationTime:(CMTime)pts {
    CVPixelBufferRef pixelBuffer = NULL;
    NSDictionary *attrs = @{
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault,
                                          (size_t)size.width,
                                          (size_t)size.height,
                                          kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                          (__bridge CFDictionaryRef)attrs,
                                          &pixelBuffer);
    if (status != kCVReturnSuccess || !pixelBuffer) return NULL;

    CVPixelBufferLockBaseAddress(pixelBuffer, 0);

    void *yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
    size_t yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    size_t yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0);
    memset(yPlane, 16, yBytesPerRow * yHeight);

    void *uvPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
    size_t uvBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    size_t uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1);
    memset(uvPlane, 128, uvBytesPerRow * uvHeight);

    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

    CMVideoFormatDescriptionRef formatDesc = NULL;
    CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, &formatDesc);

    CMSampleBufferRef sampleBuffer = NULL;
    CMSampleTimingInfo timing = {
        .duration = CMTimeMake(1, 30),
        .presentationTimeStamp = pts,
        .decodeTimeStamp = kCMTimeInvalid,
    };

    CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault,
                                       pixelBuffer,
                                       YES,
                                       NULL, NULL,
                                       formatDesc,
                                       &timing,
                                       &sampleBuffer);

    if (formatDesc) CFRelease(formatDesc);
    CVPixelBufferRelease(pixelBuffer);

    return sampleBuffer;
}

#pragma mark - Lifecycle

- (void)start {
    @synchronized (self) {
        self.isRunning = YES;
        self.startTime = CMTimeMakeWithSeconds(CACurrentMediaTime(), 1000000);
    }
}

- (void)stop {
    @synchronized (self) {
        self.isRunning = NO;
    }
}

@end
