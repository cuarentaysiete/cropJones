#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Result of SIFT + homography alignment, coordinates scaled to FULL master
/// pixels with top-left origin (OpenCV convention). Conversion to Capture
/// One's bottom-left system happens in Swift.
@interface OpenCVMatchOutput : NSObject
@property (nonatomic) NSInteger inliers;
@property (nonatomic) double confidence;      // 0...1
@property (nonatomic) double xMin;
@property (nonatomic) double xMax;
@property (nonatomic) double yMin;
@property (nonatomic) double yMax;
@property (nonatomic) double rotationDegrees; // fine tilt, (-45,45], C1 CW sign
@property (nonatomic) double orientationDegrees; // quarter turn 0/90/180/270 CW
@property (nonatomic) NSArray<NSNumber *> *quadXY;     // crop quad, native full-res top-left: [x0,y0,x1,y1,x2,y2,x3,y3]
@property (nonatomic) BOOL quadConvex;
@property (nonatomic) double areaFraction;    // crop area / master area
@property (nonatomic) BOOL aspectClose;       // crop aspect ~ reference aspect
@end

@interface OpenCVMatcher : NSObject

/// Matches a downscaled reference JPG buffer against a downscaled master buffer.
/// Returns nil when there are too few good matches or fewer than minInliers
/// RANSAC inliers (treated as \"no visual match\").
- (nullable OpenCVMatchOutput *)matchReferenceGray:(NSData *)refGray
                                             width:(NSInteger)refW
                                            height:(NSInteger)refH
                                againstMasterGray:(NSData *)masterGray
                                            width:(NSInteger)smallW
                                           height:(NSInteger)smallH
                                 masterFullWidth:(NSInteger)fullW
                                masterFullHeight:(NSInteger)fullH
                                  minGoodMatches:(NSInteger)minGood
                                      minInliers:(NSInteger)minInliers;

@end

NS_ASSUME_NONNULL_END
