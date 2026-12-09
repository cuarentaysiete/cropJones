#import "OpenCVMatcher.h"
#include <opencv2/opencv.hpp>
#include <opencv2/geometry.hpp>
#include <opencv2/features.hpp>
#include <vector>
#include <cmath>

@implementation OpenCVMatchOutput
@end

static bool quadConvex(const std::vector<cv::Point2f>& q) {
    int sign = 0;
    for (size_t i = 0; i < q.size(); i++) {
        const cv::Point2f& a = q[i];
        const cv::Point2f& b = q[(i + 1) % q.size()];
        const cv::Point2f& c = q[(i + 2) % q.size()];
        float cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x);
        int s = (cross > 0.0f) ? 1 : (cross < 0.0f) ? -1 : 0;
        if (s != 0) {
            if (sign == 0) sign = s;
            else if (sign != s) return false;
        }
    }
    return true;
}

@implementation OpenCVMatcher

- (nullable OpenCVMatchOutput *)matchReferenceGray:(NSData *)refGray
                                             width:(NSInteger)refW
                                            height:(NSInteger)refH
                                againstMasterGray:(NSData *)masterGray
                                            width:(NSInteger)smallW
                                           height:(NSInteger)smallH
                                 masterFullWidth:(NSInteger)fullW
                                masterFullHeight:(NSInteger)fullH
                                  minGoodMatches:(NSInteger)minGood
                                      minInliers:(NSInteger)minInliers {
    if (refGray.length != (NSUInteger)(refW * refH) ||
        masterGray.length != (NSUInteger)(smallW * smallH)) {
        return nil;
    }

    cv::Mat ref((int)refH, (int)refW, CV_8UC1, (void *)refGray.bytes, (size_t)refW);
    cv::Mat mas((int)smallH, (int)smallW, CV_8UC1, (void *)masterGray.bytes, (size_t)smallW);

    // Tuned for soft studio tones: more octave layers, much lower contrast
    // threshold and wider edge rejection => far more keypoints than defaults
    // (defaults found only a handful of points on smooth gradient backgrounds).
    auto sift = cv::SIFT::create(4000, 5, 0.01, 20.0);
    std::vector<cv::KeyPoint> rKP, mKP;
    cv::Mat rDesc, mDesc;
    try {
        sift->detectAndCompute(ref, cv::noArray(), rKP, rDesc);
        sift->detectAndCompute(mas, cv::noArray(), mKP, mDesc);
    } catch (const cv::Exception &) {
        return nil;
    }
    if (rDesc.empty() || mDesc.empty()) return nil;

    cv::BFMatcher matcher(cv::NORM_L2);
    std::vector<std::vector<cv::DMatch>> knn;
    matcher.knnMatch(rDesc, mDesc, knn, 2);

    // Lowe's ratio test at 0.7
    std::vector<cv::DMatch> good;
    for (auto &m : knn) {
        if (m.size() >= 2 && m[0].distance < 0.7f * m[1].distance) good.push_back(m[0]);
    }
    if ((NSInteger)good.size() < minGood || (NSInteger)good.size() < 10) return nil;

    std::vector<cv::Point2f> srcPts, dstPts;
    srcPts.reserve(good.size());
    dstPts.reserve(good.size());
    for (auto &m : good) {
        srcPts.push_back(rKP[m.queryIdx].pt);   // reference (cropped JPG)
        dstPts.push_back(mKP[m.trainIdx].pt);   // downscaled master
    }

    cv::Mat mask;
    cv::Mat H;
    try {
        const double thrH = fmax(2.0, 2.5 * (double)smallW / 1000.0);
        H = cv::findHomography(srcPts, dstPts, cv::RANSAC, thrH, mask);
    } catch (const cv::Exception &) {
        return nil;
    }
    if (H.empty()) return nil;
    int inliers = cv::countNonZero(mask);
    if (inliers < (int)minInliers) return nil;

    // Project the 4 corners of the reference onto the downscaled master.
    std::vector<cv::Point2f> corners = {
        cv::Point2f(0, 0),
        cv::Point2f(0, (float)refH),
        cv::Point2f((float)refW, (float)refH),
        cv::Point2f((float)refW, 0)
    };
    // Prefer a SIMILARITY fit (rotation+uniform scale+translation): studio
    // shots are near-similarity and a 4-DOF model extrapolates the reference
    // corners far more accurately than an 8-DOF homography, which can warp or
    // bloat the quad from perspective noise on sparse matches.
    std::vector<cv::Point2f> srcIn, dstIn;
    for (size_t i = 0; i < good.size(); i++) {
        if (mask.at<char>(i, 0) != 0) { srcIn.push_back(srcPts[i]); dstIn.push_back(dstPts[i]); }
    }
    // Spatial coverage: inliers must span at least 2 quadrants of the
    // reference frame, otherwise the fit extrapolates corners from points
    // clustered on one side (the classic "slightly-off crop" failure).
    int quadMask = 0;
    for (size_t i = 0; i < good.size(); i++) {
        if (mask.at<char>(i, 0) != 0) {
            const cv::Point2f &p = srcPts[i];
            int q = ((p.x < refW * 0.5f) ? 0 : 2) + ((p.y < refH * 0.5f) ? 0 : 1);
            quadMask |= (1 << q);
        }
    }
    int quads = 0; for (int b = 0; b < 4; b++) if (quadMask & (1 << b)) quads++;
    if (quads < 2) return nil;

    cv::Mat M;
    if (srcIn.size() >= 4) {
        const double thrM = fmax(1.0, 1.5 * (double)smallW / 1000.0);
        try { M = cv::estimateAffinePartial2D(srcIn, dstIn, cv::noArray(), cv::RANSAC, thrM); }
        catch (const cv::Exception &) { M = cv::Mat(); }
    }
    std::vector<cv::Point2f> proj;
    if (!M.empty()) {
        for (auto &c0 : corners) {
            double x = M.at<double>(0, 0) * c0.x + M.at<double>(0, 1) * c0.y + M.at<double>(0, 2);
            double y = M.at<double>(1, 0) * c0.x + M.at<double>(1, 1) * c0.y + M.at<double>(1, 2);
            proj.push_back(cv::Point2f((float)x, (float)y));
        }
    } else {
        cv::perspectiveTransform(corners, proj, H);
    }

    const double scaleX = (double)fullW / (double)smallW;
    const double scaleY = (double)fullH / (double)smallH;
    for (auto &p : proj) { p.x *= scaleX; p.y *= scaleY; }

    // Convexity of the RAW projected quad detects bad perspective fit.
    bool convex = quadConvex(proj);

    // Rotation estimate from the linear part, wrapped to (-180,180].
    double angleRaw = 0.0;
    if (!M.empty()) {
        angleRaw = atan2(M.at<double>(1, 0) - M.at<double>(0, 1),
                         M.at<double>(0, 0) + M.at<double>(1, 1)) * 180.0 / CV_PI;
    } else if (H.depth() == CV_64F) {
        angleRaw = atan2(H.at<double>(1, 0), H.at<double>(0, 0)) * 180.0 / CV_PI;
    } else {
        angleRaw = atan2(H.at<float>(1, 0), H.at<float>(0, 0)) * 180.0 / CV_PI;
    }

    // C1 convention: positive angles rotate clockwise; quarter turns live in
    // `orientation` (integer), fine tilt in `rotation` (|.| <= 45). The fitted
    // ref->master angle is the NEGATIVE of the C1 display angle.
    double theta = -angleRaw;                       // C1 CW total
    while (theta > 180.0) theta -= 360.0;
    while (theta <= -180.0) theta += 360.0;
    long q = lround(theta / 90.0);
    // Snap ONLY near true quarter turns (q != 0). Snapping at q == 0 used to
    // erase genuine small tilts of 1-4 degrees (editorial scans), which made
    // CropJones write an untilted crop and displace it.
    if (q != 0 && fabs(theta - q * 90.0) < 4.0) theta = q * 90.0;
    double fine = theta - q * 90.0;                        // guaranteed |fine| <= 45
    double orient = fmod(q * 90.0 + 360.0, 360.0);          // 0/90/180/270 CW

    // Un-rotate the projected quad CW by theta about its centroid -> axis-aligned
    // rect in the MASTER's native (unrotated) pixel space (used for confidence
    // checks only; C1 crop is computed in Swift from quadPoints + angles).
    cv::Point2f cent{0, 0};
    for (auto &p : proj) { cent.x += p.x / 4.0f; cent.y += p.y / 4.0f; }
    const double a = theta * CV_PI / 180.0;                // CW in y-down coords
    const float ca = (float)cos(a), sa = (float)sin(a);
    std::vector<cv::Point2f> upright;
    for (auto &p : proj) {
        float qx = p.x - cent.x, qy = p.y - cent.y;
        upright.push_back(cv::Point2f(ca * qx - sa * qy + cent.x,  sa * qx + ca * qy + cent.y));
    }
    double xMin = DBL_MAX, xMax = -DBL_MAX, yMin = DBL_MAX, yMax = -DBL_MAX;
    for (auto &p : upright) {
        p.x = (float)fmax(0.0, fmin((double)p.x, (double)fullW));
        p.y = (float)fmax(0.0, fmin((double)p.y, (double)fullH));
        xMin = fmin(xMin, p.x); xMax = fmax(xMax, p.x);
        yMin = fmin(yMin, p.y); yMax = fmax(yMax, p.y);
    }
    double cropW = xMax - xMin, cropH = yMax - yMin;
    double areaFraction = (cropW * cropH) / ((double)fullW * (double)fullH);
    double refAspect = (double)refH / (double)refW;
    double rectAspect = (cropW > 1.0 && cropH > 1.0) ? (cropH / cropW) : 0.0;
    bool aspectClose = fabs(refAspect - rectAspect) / fmax(refAspect, 1e-6) < 0.15;

    double confidence = fmin(1.0, (double)inliers / 60.0);
    if (quads < 3) confidence *= 0.7;
    if (!aspectClose) confidence *= 0.9;
    if (areaFraction < 0.01) confidence *= 0.5;
    if (!convex) confidence *= 0.3;

    NSMutableArray<NSNumber *> *quad = [NSMutableArray arrayWithCapacity:8];
    for (auto &p : proj) {
        [quad addObject:@(p.x)]; [quad addObject:@(p.y)];
    }

    OpenCVMatchOutput *out = [OpenCVMatchOutput new];
    out.inliers = inliers;
    out.confidence = confidence;
    out.xMin = xMin; out.xMax = xMax; out.yMin = yMin; out.yMax = yMax;
    out.rotationDegrees = (fabs(fine) < 0.15) ? 0.0 : fine;
    out.orientationDegrees = orient;
    out.quadXY = quad;
    out.quadConvex = convex;
    out.areaFraction = areaFraction;
    out.aspectClose = aspectClose;
    return out;
}

@end
