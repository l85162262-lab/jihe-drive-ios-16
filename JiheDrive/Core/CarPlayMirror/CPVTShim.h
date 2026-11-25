#ifndef CPVTShim_h
#define CPVTShim_h

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

/// 用 C 直调 VideoToolbox 解码接口。
/// Swift 侧只有 iOS 17 的 outputHandler 版本可见，iOS 16 部署目标下编译不过，
/// 而 C 接口本身从 iOS 8 起就存在，故在此桥接一层。
OSStatus CPVTDecodeFrame(VTDecompressionSessionRef session, CMSampleBufferRef sampleBuffer);

#endif /* CPVTShim_h */
