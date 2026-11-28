// SPDX-License-Identifier: MIT
#include "facade_harness.h"
#include "../vic_convert.h"
#include "bazel/testing/fresh_process.h"

#include <atomic>
#include <vector>

namespace {

using namespace harness;

std::vector<gm20b::SwitchVicRequest> gVicRequests;
std::vector<TegraGM20BAbiEventUse> gJobWaits;
std::atomic<int> gVicResult{KERN_SUCCESS};

int mockVicSubmit(const gm20b::SwitchVicRequest &req)
{
    gVicRequests.push_back(req);
    return gVicResult.load(std::memory_order_acquire);
}

int captureJobWaits(uint32_t method, const void *input)
{
    if (method != TegraGM20BMethodSubmitJob || !input)
        return KERN_SUCCESS;
    const auto *addr = static_cast<const TegraGM20BAbiSubmitAddress *>(input);
    if (!addr->address || addr->bytes < sizeof(TegraGM20BAbiJob))
        return KERN_SUCCESS;
    const auto *bytes = reinterpret_cast<const uint8_t *>(uintptr_t(addr->address));
    const auto *job = reinterpret_cast<const TegraGM20BAbiJob *>(bytes);
    if (!(job->flags & TegraGM20BJobHasEvents))
        return KERN_SUCCESS;
    size_t off = sizeof(TegraGM20BAbiJob) + job->push_count * sizeof(TegraGM20BAbiPush) +
                 job->shared_count * sizeof(TegraGM20BAbiSurfaceUse);
    if (job->flags & TegraGM20BJobAdmission)
        off += sizeof(TegraGM20BAbiSubmitAdmission);
    if (job->flags & TegraGM20BJobFulfills)
        off += sizeof(TegraGM20BAbiJobPromises);
    if (off + sizeof(TegraGM20BAbiSubmitEvents) > addr->bytes)
        return KERN_SUCCESS;
    const auto *ev = reinterpret_cast<const TegraGM20BAbiSubmitEvents *>(bytes + off);
    off += sizeof(TegraGM20BAbiSubmitEvents);
    if (off + ev->wait_count * sizeof(TegraGM20BAbiEventUse) <= addr->bytes) {
        const auto *waits = reinterpret_cast<const TegraGM20BAbiEventUse *>(bytes + off);
        for (uint32_t i = 0; i < ev->wait_count; ++i)
            gJobWaits.push_back(waits[i]);
    }
    return KERN_SUCCESS;
}

void expectCompletedRaw(id<MTLCommandBuffer> cb)
{
    ASSERT_EQ(cb.status, MTLCommandBufferStatusCompleted) << (cb.error ? cb.error.description.UTF8String : "");
    NSString *p = ((NSString * (*)(id, SEL)) objc_msgSend)(cb, sel_registerName("switchMetalPath"));
    EXPECT_TRUE([p isEqualToString:@"gm20b"]) << (p ? p.UTF8String : "(nil)");
}

IOSurfaceRef makeNv12Surface(uint32_t w, uint32_t h, uint32_t fourcc = '420v')
{
    const uint32_t lumaPitch = (w + 63u) & ~63u;
    const uint32_t chromaPitch = (w + 63u) & ~63u;
    const uint32_t lumaSize = lumaPitch * h;
    const uint32_t chromaOffset = (lumaSize + 4095u) & ~4095u;
    const uint32_t chromaSize = chromaPitch * (h / 2);
    NSArray *planes = @[
        @{
            (id)kIOSurfacePlaneWidth : @(w),
            (id)kIOSurfacePlaneHeight : @(h),
            (id)kIOSurfacePlaneBytesPerElement : @1,
            (id)kIOSurfacePlaneBytesPerRow : @(lumaPitch),
            (id)kIOSurfacePlaneOffset : @0,
            (id)kIOSurfacePlaneSize : @(lumaSize),
        },
        @{
            (id)kIOSurfacePlaneWidth : @(w / 2),
            (id)kIOSurfacePlaneHeight : @(h / 2),
            (id)kIOSurfacePlaneBytesPerElement : @2,
            (id)kIOSurfacePlaneBytesPerRow : @(chromaPitch),
            (id)kIOSurfacePlaneOffset : @(chromaOffset),
            (id)kIOSurfacePlaneSize : @(chromaSize),
        },
    ];
    return IOSurfaceCreate((__bridge CFDictionaryRef) @{
        (id)kIOSurfaceWidth : @(w),
        (id)kIOSurfaceHeight : @(h),
        (id)kIOSurfacePixelFormat : @(fourcc),
        (id)kIOSurfaceAllocSize : @(chromaOffset + chromaSize),
        (id)kIOSurfacePlaneInfo : planes,
    });
}

void eligibilityRulesMatchVicCapabilities()
{
    gm20b::YcbcrFacts f;
    f.pixelFormat = 500;
    f.fourcc = gm20b::vicFourcc('4', '2', '0', 'v');
    f.plane = 0;
    f.planes = 2;
    f.width = f.surfaceWidth = 1280;
    f.height = f.surfaceHeight = 720;
    f.simple = true;
    f.levels = 1;
    gm20b::YcbcrPlan plan;
    plan.output = gm20b::YcbcrConverted;
    EXPECT_TRUE(gm20b::vicYcbcrEligible(f, plan));

    f.fourcc = gm20b::vicFourcc('4', '2', '0', 'f');
    EXPECT_TRUE(gm20b::vicYcbcrEligible(f, plan));

    gm20b::YcbcrPlan srgbPlan = plan;
    srgbPlan.output = gm20b::YcbcrSrgb;
    EXPECT_FALSE(gm20b::vicYcbcrEligible(f, srgbPlan));

    gm20b::YcbcrPlan windowPlan = plan;
    windowPlan.window = true;
    EXPECT_FALSE(gm20b::vicYcbcrEligible(f, windowPlan));

    gm20b::YcbcrFacts sub = f;
    sub.width = 640;
    EXPECT_FALSE(gm20b::vicYcbcrEligible(sub, plan));

    gm20b::YcbcrFacts small = f;
    small.width = small.surfaceWidth = 2;
    small.height = small.surfaceHeight = 2;
    EXPECT_FALSE(gm20b::vicYcbcrEligible(small, plan));

    gm20b::YcbcrFacts tenBit = f;
    tenBit.pixelFormat = 505;
    tenBit.fourcc = gm20b::vicFourcc('x', '4', '2', '0');
    EXPECT_FALSE(gm20b::vicYcbcrEligible(tenBit, plan));

    gm20b::YcbcrFacts onePlane = f;
    onePlane.pixelFormat = 562;
    onePlane.fourcc = gm20b::vicFourcc('2', 'v', 'u', 'y');
    onePlane.planes = 0;
    EXPECT_TRUE(gm20b::vicYcbcrEligible(onePlane, plan));

    onePlane.pixelFormat = 501;
    EXPECT_FALSE(gm20b::vicYcbcrEligible(onePlane, plan)) << "'2vuy' is reversed (562), not 501";
    onePlane.fourcc = gm20b::vicFourcc('y', 'u', 'v', 's');
    EXPECT_TRUE(gm20b::vicYcbcrEligible(onePlane, plan));

    const gm20b::SwitchVicRequest req = gm20b::makeVicConvertRequest(11, 22, 1280, 720, 33, 44);
    EXPECT_EQ(req.src_id, 11u);
    EXPECT_EQ(req.dst_id, 22u);
    EXPECT_EQ(req.src_w, uint64_t(1280) << 16);
    EXPECT_EQ(req.src_h, uint64_t(720) << 16);
    EXPECT_EQ(req.dst_w, 1280u);
    EXPECT_EQ(req.dst_h, 720u);
    EXPECT_EQ(req.dst_event_port, 33u);
    EXPECT_EQ(req.dst_signal, 44u);
    EXPECT_EQ(req.flags, gm20b::kSwitchVicFlagSkipCallback | gm20b::kSwitchVicFlagAlphaOverride);
    EXPECT_EQ(req.alpha_override, 0xffu);
}

void eligibleYcbcrOffloadsToVicWithSharedEventSync()
{
    gVicRequests.clear();
    gJobWaits.clear();
    gVicResult.store(KERN_SUCCESS, std::memory_order_release);
    kernel_model::model.kernelEvents = true;
    gm20b::setSwitchVicSubmitHookForTest(mockVicSubmit);
    kernel_model::arriving.store(captureJobWaits, std::memory_order_release);

    gm20b::PackEntry texEntry = {};
    texEntry.kind = gm20b::EntryTexture;
    texEntry.stage = 2;
    id<MTLDevice> device = open(writePack(packKey(MTLPixelFormatBGRA8Unorm), {}, {}, true, "",
                                          {{"raw.ycbcr.ycbcr_converted_frag", MTLPixelFormatRGBA16Float}}, {texEntry}));
    ASSERT_TRUE(device != nil);
    IOSurfaceRef s = makeNv12Surface(64, 64);
    ASSERT_TRUE(s != nullptr);
    MTLTextureDescriptor *d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(500) width:64 height:64 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    SwitchMetalTexture *ycbcr = (SwitchMetalTexture *)[device newTextureWithDescriptor:d iosurface:s plane:0];
    CFRelease(s);
    ASSERT_TRUE(ycbcr != nil && ycbcr->_gm20bOk);
    EXPECT_TRUE(ycbcr->_vicEligible);
    EXPECT_NE(ycbcr->_vicDstSurface, nullptr);
    EXPECT_EQ(ycbcr->_raw.format, 70u) << "VIC destination surface is imported as RGBA8Unorm";

    MTLTextureDescriptor *dstDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:64
                                                                                      height:64
                                                                                   mipmapped:NO];
    dstDesc.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> dst = [device newTextureWithDescriptor:dstDesc];
    id<MTLLibrary> lib = [device newLibraryWithURL:[NSURL fileURLWithPath:@(writeMetallib().c_str())] error:nil];
    ASSERT_TRUE(lib != nil);
    id<MTLRenderPipelineState> pso =
        [device newRenderPipelineStateWithDescriptor:descriptor(lib, MTLPixelFormatBGRA8Unorm) error:nil];
    ASSERT_TRUE(dst != nil && pso != nil);

    const size_t firstJob = kernel_model::model.jobs.size();
    id<MTLCommandQueue> q = [device newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:pso];
    [enc setFragmentTexture:(id<MTLTexture>)ycbcr atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    expectCompletedRaw(cb);

    ASSERT_EQ(gVicRequests.size(), 1u);
    EXPECT_EQ(gVicRequests[0].src_id, ycbcr->_vicSrcId);
    EXPECT_EQ(gVicRequests[0].dst_id, ycbcr->_vicDstId);
    EXPECT_NE(gVicRequests[0].dst_event_port, 0u);
    EXPECT_EQ(gVicRequests[0].dst_signal, 1u);

    ASSERT_GT(kernel_model::model.jobs.size(), firstJob);
    size_t eventJobs = 0;
    for (size_t j = firstJob; j < kernel_model::model.jobs.size(); ++j)
        if (kernel_model::model.jobs[j].flags & TegraGM20BJobHasEvents)
            ++eventJobs;
    EXPECT_EQ(eventJobs, 1u) << "GM20B render job must carry shared-event wait on VIC completion";
    ASSERT_EQ(gJobWaits.size(), 1u) << "GM20B job must hardware-wait on VIC's shared-event signal";
    EXPECT_EQ(gJobWaits[0].value, 1u);
    ASSERT_TRUE(kernel_model::model.events.count(gJobWaits[0].handle));
    EXPECT_EQ(kernel_model::model.events[gJobWaits[0].handle], gVicRequests[0].dst_event_port);

    id<MTLCommandBuffer> cb2 = [q commandBuffer];
    id<MTLRenderCommandEncoder> enc2 = [cb2 renderCommandEncoderWithDescriptor:rp];
    [enc2 setRenderPipelineState:pso];
    [enc2 setFragmentTexture:(id<MTLTexture>)ycbcr atIndex:0];
    [enc2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc2 endEncoding];
    [cb2 commit];
    [cb2 waitUntilCompleted];
    expectCompletedRaw(cb2);
    EXPECT_EQ(gVicRequests.size(), 1u);

    kernel_model::arriving.store(nullptr, std::memory_order_release);
    gm20b::setSwitchVicSubmitHookForTest(nullptr);
}

void vicRefusalFallsBackToGpuConversionWithoutError()
{
    gVicRequests.clear();
    gVicResult.store(kIOReturnUnsupported, std::memory_order_release);
    kernel_model::model.kernelEvents = true;
    gm20b::setSwitchVicSubmitHookForTest(mockVicSubmit);

    gm20b::PackEntry texEntry = {};
    texEntry.kind = gm20b::EntryTexture;
    texEntry.stage = 2;
    id<MTLDevice> device = open(writePack(packKey(MTLPixelFormatBGRA8Unorm), {}, {}, true, "",
                                          {{"raw.ycbcr.ycbcr_converted_frag", MTLPixelFormatRGBA16Float}}, {texEntry}));
    ASSERT_TRUE(device != nil);
    IOSurfaceRef s = makeNv12Surface(64, 64);
    ASSERT_TRUE(s != nullptr);
    MTLTextureDescriptor *d =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(500) width:64 height:64 mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    SwitchMetalTexture *ycbcr = (SwitchMetalTexture *)[device newTextureWithDescriptor:d iosurface:s plane:0];
    CFRelease(s);
    ASSERT_TRUE(ycbcr != nil && ycbcr->_gm20bOk && ycbcr->_vicEligible);
    const uint32_t originalTic = ycbcr->_raw.tic;

    MTLTextureDescriptor *dstDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                       width:64
                                                                                      height:64
                                                                                   mipmapped:NO];
    dstDesc.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> dst = [device newTextureWithDescriptor:dstDesc];
    id<MTLLibrary> lib = [device newLibraryWithURL:[NSURL fileURLWithPath:@(writeMetallib().c_str())] error:nil];
    ASSERT_TRUE(lib != nil);
    id<MTLRenderPipelineState> pso =
        [device newRenderPipelineStateWithDescriptor:descriptor(lib, MTLPixelFormatBGRA8Unorm) error:nil];
    ASSERT_TRUE(dst != nil && pso != nil);

    id<MTLCommandBuffer> cb = [[device newCommandQueue] commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:pso];
    [enc setFragmentTexture:(id<MTLTexture>)ycbcr atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    expectCompletedRaw(cb);

    EXPECT_EQ(gVicRequests.size(), 1u);
    EXPECT_TRUE(ycbcr->_vicFailed);
    EXPECT_FALSE(ycbcr->_vicEligible);
    EXPECT_EQ(ycbcr->_vicDstSurface, nullptr);
    EXPECT_EQ(ycbcr->_raw.format, 115u) << "fallback switches backing to standard RGBA16Float GPU conversion image";
    EXPECT_EQ(ycbcr->_raw.tic, originalTic) << "TIC slot index is preserved across in-place GPU fallback";
    EXPECT_NE(ycbcr->_raw.luma, nullptr);

    gm20b::setSwitchVicSubmitHookForTest(nullptr);
}

}  // namespace

TEST(GM20BVicConvert, EligibilityRulesMatchVicCapabilities)
{
    eligibilityRulesMatchVicCapabilities();
}

TEST(GM20BVicConvert, EligibleYcbcrOffloadsToVicWithSharedEventSync)
{
    switch_ios::test::ExpectPassesInFreshProcess(eligibleYcbcrOffloadsToVicWithSharedEventSync);
}

TEST(GM20BVicConvert, VicRefusalFallsBackToGpuConversionWithoutError)
{
    switch_ios::test::ExpectPassesInFreshProcess(vicRefusalFallsBackToGpuConversionWithoutError);
}
