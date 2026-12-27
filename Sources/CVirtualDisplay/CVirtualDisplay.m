#import "CVirtualDisplay.h"
#import <dispatch/dispatch.h>

// Private classes exported by CoreGraphics on macOS 14+. Declared here rather
// than in a public header so the wrapper is the only place that touches them.
@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint32_t maxPixelsWide;
@property (nonatomic) uint32_t maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) uint32_t productID;
@property (nonatomic) uint32_t vendorID;
@property (nonatomic) uint32_t serialNum;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width
                       height:(uint32_t)height
                  refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) uint32_t hiDPI;
@property (nonatomic, copy) NSArray *modes;
@property (nonatomic) uint32_t rotation;
@property (nonatomic) double refreshDeadline;
@end

@interface CGVirtualDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation PolyptychVirtualDisplay {
    CGVirtualDisplay *_display;
    NSString *_name;
}

- (nullable instancetype)initWithWidth:(uint32_t)width
                                height:(uint32_t)height
                           refreshRate:(double)refreshRate
                                 hiDPI:(BOOL)hiDPI
                                  name:(NSString *)name {
    self = [super init];
    if (!self) {
        return nil;
    }

    CGVirtualDisplayDescriptor *descriptor = [[CGVirtualDisplayDescriptor alloc] init];
    descriptor.name = name;
    descriptor.maxPixelsWide = width;
    descriptor.maxPixelsHigh = height;
    // A 16:9-ish physical size so macOS picks a sensible DPI/UI scale.
    descriptor.sizeInMillimeters = CGSizeMake(600.0, 355.5);
    descriptor.productID = 0x504C5954; // "PLYT"
    descriptor.vendorID = 0x1234;
    descriptor.serialNum = 1;
    descriptor.queue = dispatch_get_main_queue();

    _display = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
    if (!_display) {
        return nil;
    }

    if (![self applyModeWithWidth:width height:height refreshRate:refreshRate hiDPI:hiDPI]) {
        _display = nil;
        return nil;
    }

    _name = [name copy];
    return self;
}

- (BOOL)applyModeWithWidth:(uint32_t)width
                    height:(uint32_t)height
               refreshRate:(double)refreshRate
                     hiDPI:(BOOL)hiDPI {
    if (!_display) {
        return NO;
    }

    CGVirtualDisplayMode *mode = [[CGVirtualDisplayMode alloc] initWithWidth:width
                                                                      height:height
                                                                 refreshRate:refreshRate];
    CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = @[mode];
    settings.rotation = 0;
    settings.refreshDeadline = 0.0;

    return [_display applySettings:settings];
}

- (CGDirectDisplayID)displayID {
    return _display ? _display.displayID : kCGNullDirectDisplay;
}

- (NSString *)name {
    return _name ?: @"";
}

- (void)invalidate {
    _display = nil;
}

- (void)dealloc {
    _display = nil;
}

@end
