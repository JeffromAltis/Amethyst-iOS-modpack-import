// AmethystVkUpscale: MetalFX spatial upscaler for the Vulkan (MoltenVK) path.
//
// LWJGL and SDL load this library instead of libMoltenVK.dylib when the "MetalFX upscaling"
// preference is on at launch. Every Vulkan call goes straight to MoltenVK, except:
//   vkCreateMetalSurfaceEXT / vkCreateIOSSurfaceMVK  remember which CAMetalLayer a surface draws into
//   vkCreateSwapchainKHR                              adds SAMPLED usage so MetalFX can read the image
//   vkQueuePresentKHR                                 upscales the image with MetalFX into an overlay layer
//
// The game keeps rendering at the low resolution chosen by the Resolution setting. An extra CAMetalLayer,
// a sublayer of the game's layer at the screen's full pixel size, shows the MetalFX output on top.
// The upscale is committed on MoltenVK's own MTLCommandQueue right before MoltenVK's present, so it runs
// after the game's rendering of that image.
//
// The "AmethystUpscalerChanged" notification (userInfo @"enabled") switches between MetalFX and plain
// Core Animation stretching while the game runs. (The PNG comparison dump below is kept for debugging; nothing
// requests it any more - set dumpPending to use it.)

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#include <dlfcn.h>
#include <stdatomic.h>

#define VK_USE_PLATFORM_METAL_EXT
#define VK_USE_PLATFORM_IOS_MVK
#include <vulkan/vulkan.h>

// MetalFX is weak-linked and only used after the runtime class check in Upscale()
#pragma clang diagnostic ignored "-Wunguarded-availability-new"

#define LOG(fmt, ...) NSLog(@"[MetalFX] " fmt, ##__VA_ARGS__)

typedef void (*PFN_GetMTLTextureMVK)(VkImage, id<MTLTexture> *);
typedef void (*PFN_GetMTLCommandQueueMVK)(VkQueue, id<MTLCommandQueue> *);

static void *mvk;
static PFN_vkGetInstanceProcAddr real_GetInstanceProcAddr;
static PFN_vkGetDeviceProcAddr real_GetDeviceProcAddr;
static PFN_vkCreateMetalSurfaceEXT real_CreateMetalSurfaceEXT;
static PFN_vkCreateIOSSurfaceMVK real_CreateIOSSurfaceMVK;
static PFN_vkCreateSwapchainKHR real_CreateSwapchainKHR;
static PFN_vkDestroySwapchainKHR real_DestroySwapchainKHR;
static PFN_vkGetSwapchainImagesKHR real_GetSwapchainImagesKHR;
static PFN_vkQueuePresentKHR real_QueuePresentKHR;
static PFN_GetMTLTextureMVK mvk_GetMTLTexture;
static PFN_GetMTLCommandQueueMVK mvk_GetMTLCommandQueue;

// ---- state ----

@interface AMUpSwapchain : NSObject
@property(nonatomic) VkDevice device;
@property(nonatomic, strong) CAMetalLayer *gameLayer;
@property(nonatomic) NSArray<NSNumber *> *images; // VkImage handles
@end
@implementation AMUpSwapchain
@end

static NSLock *lock;
static NSMutableDictionary<NSNumber *, CAMetalLayer *> *surfaceLayers;   // VkSurfaceKHR -> layer
static NSMutableDictionary<NSNumber *, AMUpSwapchain *> *swapchains;     // VkSwapchainKHR -> info

static atomic_bool enabled = true;
static atomic_bool dumpPending = false;

// Owned by the presenting thread
static CAMetalLayer *outLayer;           // overlay layer (created on main)
static CAMetalLayer *outLayerParent;
static atomic_int outWidth, outHeight;   // overlay pixel size, written on main
static atomic_bool outVisible;
static id<MTLFXSpatialScaler> scaler;
static NSUInteger scalerInW, scalerInH, scalerOutW, scalerOutH;
static MTLPixelFormat scalerFormat;
static id<MTLTexture> scaledTex;
static BOOL scalerFailed;
static uint64_t frameNo;

// Stats (written from command buffer completion handlers)
static _Atomic double gpuMsSum;
static atomic_int gpuSamples, skipped;
static CFTimeInterval lastStatTime;

// ---- overlay layer (main thread) ----

static UIView *ViewForLayer(CALayer *layer) {
    for (CALayer *l = layer; l; l = l.superlayer) {
        if ([l.delegate isKindOfClass:UIView.class]) return (UIView *)l.delegate;
    }
    return nil;
}

// Creates/moves/resizes the overlay to cover gameLayer at the screen's native pixel size.
static void UpdateOverlayOnMain(CAMetalLayer *gameLayer, id<MTLDevice> device) {
    UIView *view = ViewForLayer(gameLayer);
    UIScreen *screen = view.window.screen ?: UIScreen.mainScreen;
    CGFloat scale = screen.scale;
    CGSize pts = gameLayer.bounds.size;
    int w = (int)lround(pts.width * scale), h = (int)lround(pts.height * scale);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!outLayer) {
        outLayer = [CAMetalLayer layer];
        outLayer.device = device;
        outLayer.framebufferOnly = NO;
        outLayer.opaque = YES;
        outLayer.hidden = YES;
        outLayer.maximumDrawableCount = 3;
        outLayer.allowsNextDrawableTimeout = YES;
        outLayer.magnificationFilter = kCAFilterNearest;
    }
    if (outLayerParent != gameLayer) {
        [outLayer removeFromSuperlayer];
        [gameLayer addSublayer:outLayer];
        outLayerParent = gameLayer;
    }
    outLayer.contentsScale = scale;
    outLayer.frame = gameLayer.bounds;
    if (w > 0 && h > 0 && (!CGSizeEqualToSize(outLayer.drawableSize, CGSizeMake(w, h)))) {
        outLayer.drawableSize = CGSizeMake(w, h);
        LOG(@"overlay %dx%d (screen scale %.2f, game layer %.0fx%.0f pt, game drawable %.0fx%.0f)",
            w, h, scale, pts.width, pts.height, gameLayer.drawableSize.width, gameLayer.drawableSize.height);
    }
    BOOL show = atomic_load(&outVisible);
    if (outLayer.hidden == show) outLayer.hidden = !show;
    [CATransaction commit];
    atomic_store(&outWidth, w);
    atomic_store(&outHeight, h);
}

static void SetOverlayVisible(BOOL visible) {
    if (atomic_exchange(&outVisible, visible) == visible) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        outLayer.hidden = !visible;
        [CATransaction commit];
    });
}

// ---- PNG dump ----

static void WritePNG(id<MTLBuffer> buf, NSUInteger w, NSUInteger h, NSUInteger rowBytes, BOOL bgra, NSString *path) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo info = bgra ? (kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst)
                             : (kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast);
    CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, buf.contents, rowBytes * h, NULL);
    CGImageRef img = CGImageCreate(w, h, 8, 32, rowBytes, cs, info, dp, NULL, false, kCGRenderingIntentDefault);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                                CFSTR("public.png"), 1, NULL);
    if (dst && img) {
        CGImageDestinationAddImage(dst, img, NULL);
        CGImageDestinationFinalize(dst);
        LOG(@"wrote %@", path);
    }
    if (dst) CFRelease(dst);
    if (img) CGImageRelease(img);
    CGDataProviderRelease(dp);
    CGColorSpaceRelease(cs);
}

static BOOL Is8BitColor(MTLPixelFormat f, BOOL *bgra) {
    switch (f) {
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: *bgra = YES; return YES;
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB: *bgra = NO; return YES;
        default: return NO;
    }
}

static id<MTLBuffer> EncodeReadback(id<MTLBlitCommandEncoder> blit, id<MTLTexture> tex) {
    NSUInteger rowBytes = tex.width * 4;
    id<MTLBuffer> buf = [tex.device newBufferWithLength:rowBytes * tex.height options:MTLResourceStorageModeShared];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(tex.width, tex.height, 1) toBuffer:buf destinationOffset:0
      destinationBytesPerRow:rowBytes destinationBytesPerImage:rowBytes * tex.height];
    return buf;
}

// ---- the upscale ----

static void Upscale(VkQueue queue, AMUpSwapchain *sc, uint32_t imageIndex) {
    frameNo++;
    BOOL on = atomic_load(&enabled);
    CAMetalLayer *game = sc.gameLayer;
    if (!game || imageIndex >= sc.images.count) return;

    id<MTLTexture> src = nil;
    mvk_GetMTLTexture((VkImage)sc.images[imageIndex].unsignedLongLongValue, &src);
    id<MTLCommandQueue> q = nil;
    mvk_GetMTLCommandQueue(queue, &q);
    if (!src || !q) return;

    // Keep the overlay matching the game layer (cheap; every 60 frames and on the first frame).
    if (frameNo % 60 == 1 || outLayerParent != game) {
        id<MTLDevice> dev = q.device;
        dispatch_async(dispatch_get_main_queue(), ^{ UpdateOverlayOnMain(game, dev); });
    }

    // Stats every 5 s
    CFTimeInterval now = CACurrentMediaTime();
    if (now - lastStatTime > 5.0) {
        int n = atomic_exchange(&gpuSamples, 0);
        double sum = atomic_exchange(&gpuMsSum, 0.0);
        int sk = atomic_exchange(&skipped, 0);
        if (lastStatTime > 0)
            LOG(@"%s %lux%lu -> %dx%d fmt=%lu: %d upscales, avg GPU %.3f ms, %d skipped",
                on ? "on" : "off", (unsigned long)src.width, (unsigned long)src.height,
                atomic_load(&outWidth), atomic_load(&outHeight), (unsigned long)src.pixelFormat,
                n, n ? sum / n : 0.0, sk);
        lastStatTime = now;
    }

    int ow = atomic_load(&outWidth), oh = atomic_load(&outHeight);
    if (!on || scalerFailed || ow <= 0 || oh <= 0 || (src.width >= (NSUInteger)ow && src.height >= (NSUInteger)oh)) {
        SetOverlayVisible(NO);
        return;
    }
    if (!outLayer || outLayer.pixelFormat != src.pixelFormat) {
        if (outLayer) {
            MTLPixelFormat f = src.pixelFormat;
            dispatch_async(dispatch_get_main_queue(), ^{ outLayer.pixelFormat = f; });
        }
        atomic_fetch_add(&skipped, 1);
        return;
    }

    if (NSClassFromString(@"MTLFXSpatialScalerDescriptor")) { // MetalFX: iOS 16+, weak-linked
        if (!scaler || scalerInW != src.width || scalerInH != src.height || scalerOutW != (NSUInteger)ow ||
            scalerOutH != (NSUInteger)oh || scalerFormat != src.pixelFormat) {
            if (![MTLFXSpatialScalerDescriptor supportsDevice:q.device]) {
                LOG(@"MetalFX spatial scaler not supported on %@", q.device.name);
                scalerFailed = YES;
                return;
            }
            MTLFXSpatialScalerDescriptor *d = [MTLFXSpatialScalerDescriptor new];
            d.inputWidth = src.width;
            d.inputHeight = src.height;
            d.outputWidth = ow;
            d.outputHeight = oh;
            d.colorTextureFormat = src.pixelFormat;
            d.outputTextureFormat = src.pixelFormat;
            BOOL srgb = src.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB || src.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB;
            d.colorProcessingMode = srgb ? MTLFXSpatialScalerColorProcessingModeLinear
                                         : MTLFXSpatialScalerColorProcessingModePerceptual;
            scaler = [d newSpatialScalerWithDevice:q.device];
            if (!scaler) {
                LOG(@"newSpatialScalerWithDevice failed (fmt %lu)", (unsigned long)src.pixelFormat);
                scalerFailed = YES;
                return;
            }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                         width:ow height:oh mipmapped:NO];
            td.usage = scaler.outputTextureUsage;
            td.storageMode = MTLStorageModePrivate;
            scaledTex = [q.device newTextureWithDescriptor:td];
            scalerInW = src.width; scalerInH = src.height; scalerOutW = ow; scalerOutH = oh;
            scalerFormat = src.pixelFormat;
            LOG(@"scaler %lux%lu -> %dx%d, fmt %lu, %s, src usage 0x%lx, needs in 0x%lx out 0x%lx",
                (unsigned long)src.width, (unsigned long)src.height, ow, oh, (unsigned long)src.pixelFormat,
                srgb ? "linear" : "perceptual", (unsigned long)src.usage,
                (unsigned long)scaler.colorTextureUsage, (unsigned long)scaler.outputTextureUsage);
            if (!(src.usage & MTLTextureUsageShaderRead)) {
                LOG(@"game image is not readable (framebufferOnly?); disabling");
                scalerFailed = YES;
                return;
            }
        }

        id<CAMetalDrawable> drawable = [outLayer nextDrawable];
        if (!drawable || drawable.texture.width != (NSUInteger)ow || drawable.texture.height != (NSUInteger)oh) {
            atomic_fetch_add(&skipped, 1);
            return;
        }

        id<MTLCommandBuffer> cb = [q commandBuffer];
        cb.label = @"Amethyst MetalFX upscale";
        scaler.colorTexture = src;
        scaler.outputTexture = scaledTex;
        scaler.inputContentWidth = src.width;
        scaler.inputContentHeight = src.height;
        [scaler encodeToCommandBuffer:cb];

        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:scaledTex toTexture:drawable.texture];
        id<MTLBuffer> dumpIn = nil, dumpOut = nil;
        BOOL bgra = NO;
        if (atomic_load(&dumpPending) && Is8BitColor(src.pixelFormat, &bgra)) {
            atomic_store(&dumpPending, false);
            dumpIn = EncodeReadback(blit, src);
            dumpOut = EncodeReadback(blit, drawable.texture);
        }
        [blit endEncoding];
        [cb presentDrawable:drawable];

        NSUInteger iw = src.width, ih = src.height;
        [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
            if (b.status == MTLCommandBufferStatusCompleted) {
                double ms = (b.GPUEndTime - b.GPUStartTime) * 1000.0;
                double cur = atomic_load(&gpuMsSum);
                while (!atomic_compare_exchange_weak(&gpuMsSum, &cur, cur + ms)) {}
                atomic_fetch_add(&gpuSamples, 1);
            } else {
                LOG(@"upscale command buffer failed: %@", b.error);
            }
            if (dumpIn) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    const char *home = getenv("AME_HOME");
                    NSString *dir = [NSString stringWithFormat:@"%s/metalfx-dumps", home ? home : NSTemporaryDirectory().UTF8String];
                    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                    NSDateFormatter *df = [NSDateFormatter new];
                    df.dateFormat = @"yyyyMMdd-HHmmss";
                    NSString *stamp = [df stringFromDate:NSDate.date];
                    WritePNG(dumpIn, iw, ih, iw * 4, bgra,
                             [dir stringByAppendingFormat:@"/%@-input-%lux%lu.png", stamp, (unsigned long)iw, (unsigned long)ih]);
                    WritePNG(dumpOut, ow, oh, (NSUInteger)ow * 4, bgra,
                             [dir stringByAppendingFormat:@"/%@-metalfx-%dx%d.png", stamp, ow, oh]);
                });
            }
        }];
        [cb commit];
        SetOverlayVisible(YES);
    } else {
        scalerFailed = YES;
        LOG(@"MetalFX needs iOS 16");
    }
}

// ---- hooked Vulkan entry points ----

static VKAPI_ATTR VkResult VKAPI_CALL hk_CreateMetalSurfaceEXT(VkInstance inst, const VkMetalSurfaceCreateInfoEXT *ci,
                                                               const VkAllocationCallbacks *a, VkSurfaceKHR *s) {
    VkResult r = real_CreateMetalSurfaceEXT(inst, ci, a, s);
    if (r == VK_SUCCESS && ci->pLayer) {
        [lock lock];
        surfaceLayers[@((uint64_t)*s)] = (CAMetalLayer *)ci->pLayer;
        [lock unlock];
        LOG(@"surface %llx -> metal layer %@", (unsigned long long)*s, ci->pLayer);
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL hk_CreateIOSSurfaceMVK(VkInstance inst, const VkIOSSurfaceCreateInfoMVK *ci,
                                                             const VkAllocationCallbacks *a, VkSurfaceKHR *s) {
    VkResult r = real_CreateIOSSurfaceMVK(inst, ci, a, s);
    if (r == VK_SUCCESS && ci->pView) {
        id obj = (__bridge id)ci->pView;
        CALayer *layer = [obj isKindOfClass:CALayer.class] ? obj : ((UIView *)obj).layer;
        if ([layer isKindOfClass:CAMetalLayer.class]) {
            [lock lock];
            surfaceLayers[@((uint64_t)*s)] = (CAMetalLayer *)layer;
            [lock unlock];
            LOG(@"surface %llx -> ios view layer %p", (unsigned long long)*s, layer);
        }
    }
    return r;
}

static VKAPI_ATTR VkResult VKAPI_CALL hk_CreateSwapchainKHR(VkDevice dev, const VkSwapchainCreateInfoKHR *ci,
                                                            const VkAllocationCallbacks *a, VkSwapchainKHR *sc) {
    VkSwapchainCreateInfoKHR m = *ci;
    m.imageUsage |= VK_IMAGE_USAGE_SAMPLED_BIT; // MoltenVK then leaves framebufferOnly off
    VkResult r = real_CreateSwapchainKHR(dev, &m, a, sc);
    if (r != VK_SUCCESS) {
        LOG(@"swapchain with SAMPLED usage failed (%d), retrying unchanged", r);
        return real_CreateSwapchainKHR(dev, ci, a, sc);
    }
    AMUpSwapchain *info = [AMUpSwapchain new];
    info.device = dev;
    [lock lock];
    info.gameLayer = surfaceLayers[@((uint64_t)ci->surface)];
    swapchains[@((uint64_t)*sc)] = info;
    [lock unlock];
    LOG(@"swapchain %llx %ux%u format %d usage 0x%x layer %p", (unsigned long long)*sc,
        ci->imageExtent.width, ci->imageExtent.height, ci->imageFormat, m.imageUsage, info.gameLayer);
    return r;
}

static VKAPI_ATTR void VKAPI_CALL hk_DestroySwapchainKHR(VkDevice dev, VkSwapchainKHR sc, const VkAllocationCallbacks *a) {
    [lock lock];
    [swapchains removeObjectForKey:@((uint64_t)sc)];
    [lock unlock];
    real_DestroySwapchainKHR(dev, sc, a);
}

static VKAPI_ATTR VkResult VKAPI_CALL hk_QueuePresentKHR(VkQueue queue, const VkPresentInfoKHR *pi) {
    if (pi->swapchainCount == 1 && mvk_GetMTLTexture && mvk_GetMTLCommandQueue) {
        [lock lock];
        AMUpSwapchain *sc = swapchains[@((uint64_t)pi->pSwapchains[0])];
        [lock unlock];
        if (sc && real_GetSwapchainImagesKHR) {
            if (!sc.images) {
                uint32_t n = 0;
                real_GetSwapchainImagesKHR(sc.device, pi->pSwapchains[0], &n, NULL);
                VkImage imgs[16];
                if (n > 16) n = 16;
                real_GetSwapchainImagesKHR(sc.device, pi->pSwapchains[0], &n, imgs);
                NSMutableArray *a = [NSMutableArray arrayWithCapacity:n];
                for (uint32_t i = 0; i < n; i++) [a addObject:@((uint64_t)imgs[i])];
                sc.images = a;
            }
            @autoreleasepool {
                Upscale(queue, sc, pi->pImageIndices[0]);
            }
        }
    }
    return real_QueuePresentKHR(queue, pi);
}

static PFN_vkVoidFunction Hook(const char *name, PFN_vkVoidFunction real);

static VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL hk_GetDeviceProcAddr(VkDevice dev, const char *name) {
    return Hook(name, real_GetDeviceProcAddr(dev, name));
}

VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetInstanceProcAddr(VkInstance inst, const char *name);

static PFN_vkVoidFunction Hook(const char *name, PFN_vkVoidFunction real) {
    if (!name || strncmp(name, "vk", 2)) return real;
    const char *n = name + 2;
#define H(fn) if (!strcmp(n, #fn)) { if (!real) return NULL; if (!real_##fn) real_##fn = (void *)real; return (PFN_vkVoidFunction)hk_##fn; }
    H(CreateMetalSurfaceEXT)
    H(CreateIOSSurfaceMVK)
    H(CreateSwapchainKHR)
    H(DestroySwapchainKHR)
    H(QueuePresentKHR)
#undef H
    if (!strcmp(n, "GetSwapchainImagesKHR") && real && !real_GetSwapchainImagesKHR)
        real_GetSwapchainImagesKHR = (PFN_vkGetSwapchainImagesKHR)real;
    if (!strcmp(n, "GetDeviceProcAddr")) {
        if (!real) return NULL;
        if (!real_GetDeviceProcAddr) real_GetDeviceProcAddr = (PFN_vkGetDeviceProcAddr)real;
        return (PFN_vkVoidFunction)hk_GetDeviceProcAddr;
    }
    if (!strcmp(n, "GetInstanceProcAddr")) return (PFN_vkVoidFunction)vkGetInstanceProcAddr;
    return real;
}

__attribute__((visibility("default")))
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetInstanceProcAddr(VkInstance inst, const char *name) {
    if (!real_GetInstanceProcAddr) return NULL;
    PFN_vkVoidFunction r = Hook(name, real_GetInstanceProcAddr(inst, name));
    // Make sure the swapchain image query is available even if the game never asks for it by name first.
    if (inst && !real_GetSwapchainImagesKHR)
        real_GetSwapchainImagesKHR = (PFN_vkGetSwapchainImagesKHR)real_GetInstanceProcAddr(inst, "vkGetSwapchainImagesKHR");
    return r;
}

// Some loaders look this up instead.
__attribute__((visibility("default")))
VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vk_icdGetInstanceProcAddr(VkInstance inst, const char *name) {
    return vkGetInstanceProcAddr(inst, name);
}

// Lets callers that already hold this library check that it is the upscaler.
__attribute__((visibility("default"))) int AmethystVkUpscaleVersion(void) { return 1; }

__attribute__((constructor)) static void AMUpscaleInit(void) {
    // The upscale relies on the game's submissions being committed to the MTLCommandQueue before present.
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "1", 1);

    Dl_info info;
    dladdr((const void *)AMUpscaleInit, &info);
    NSString *dir = [@(info.dli_fname) stringByDeletingLastPathComponent];
    NSString *path = [dir stringByAppendingPathComponent:@"libMoltenVK.dylib"];
    mvk = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!mvk) {
        LOG(@"dlopen %@ failed: %s", path, dlerror());
        return;
    }
    real_GetInstanceProcAddr = (PFN_vkGetInstanceProcAddr)dlsym(mvk, "vkGetInstanceProcAddr");
    mvk_GetMTLTexture = (PFN_GetMTLTextureMVK)dlsym(mvk, "vkGetMTLTextureMVK");
    mvk_GetMTLCommandQueue = (PFN_GetMTLCommandQueueMVK)dlsym(mvk, "vkGetMTLCommandQueueMVK");
    lock = [NSLock new];
    surfaceLayers = [NSMutableDictionary new];
    swapchains = [NSMutableDictionary new];

    [NSNotificationCenter.defaultCenter addObserverForName:@"AmethystUpscalerChanged" object:nil queue:nil
                                                usingBlock:^(NSNotification *note) {
        BOOL on = [note.userInfo[@"enabled"] boolValue];
        atomic_store(&enabled, on);
        LOG(@"toggled %s", on ? "on" : "off");
    }];
    LOG(@"loaded over %@ (GetMTLTexture %s, GetMTLCommandQueue %s)", path,
        mvk_GetMTLTexture ? "ok" : "missing", mvk_GetMTLCommandQueue ? "ok" : "missing");
}
