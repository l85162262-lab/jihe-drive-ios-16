#include "CPVTShim.h"

OSStatus CPVTDecodeFrame(VTDecompressionSessionRef session, CMSampleBufferRef sampleBuffer) {
    if (session == NULL || sampleBuffer == NULL) {
        return -12903; /* kVTParameterErr */
    }
    VTDecodeInfoFlags flagsOut = 0;
    return VTDecompressionSessionDecodeFrame(session,
                                             sampleBuffer,
                                             kVTDecodeFrame_EnableAsynchronousDecompression,
                                             &flagsOut,
                                             NULL);
}
