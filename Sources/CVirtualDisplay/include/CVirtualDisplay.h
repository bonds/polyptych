#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Thin wrapper around the private CoreGraphics CGVirtualDisplay classes.
/// The display lives until -invalidate is called or the wrapper is released.
@interface PolyptychVirtualDisplay : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly, copy) NSString *name;

- (nullable instancetype)initWithWidth:(uint32_t)width
                                height:(uint32_t)height
                           refreshRate:(double)refreshRate
                                 hiDPI:(BOOL)hiDPI
                                  name:(NSString *)name;

- (BOOL)applyModeWithWidth:(uint32_t)width
                    height:(uint32_t)height
               refreshRate:(double)refreshRate
                     hiDPI:(BOOL)hiDPI;

- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
