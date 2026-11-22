// Private CoreGraphics classes for creating virtual displays. They are undocumented and may change in any macOS
// update.
//
// Written from the Objective-C runtime metadata that CoreGraphics itself reports (class_copyPropertyList and
// class_copyMethodList, macOS 26.5), declaring only what Remote uses. The types follow the runtime's type encodings:
// for example CGVirtualDisplayMode's width and height are 32-bit (`I`), and refreshRate is a double.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@class CGVirtualDisplay;

/// What to create: identity, physical size and pixel limits. Passed to -[CGVirtualDisplay initWithDescriptor:].
@interface CGVirtualDisplayDescriptor : NSObject
@property (strong, nonatomic, nullable) dispatch_queue_t queue;
@property (strong, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
/// Called on `queue` when the system tears the display down.
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable, CGVirtualDisplay * _Nullable);
@end

/// One display mode, in points.
@interface CGVirtualDisplayMode : NSObject
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

/// The modes a display offers, and whether it is Retina (hiDPI = 1). Applied with -[CGVirtualDisplay applySettings:].
@interface CGVirtualDisplaySettings : NSObject
@property (strong, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@end

/// A live virtual display. It exists while this object is alive.
@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
@property (readonly, nonatomic) NSString *name;
@property (readonly, nonatomic) unsigned int maxPixelsWide;
@property (readonly, nonatomic) unsigned int maxPixelsHigh;
@property (readonly, nonatomic) unsigned int hiDPI;
@property (readonly, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

NS_ASSUME_NONNULL_END
