// SPDX-License-Identifier: MIT
#import "TegraGM20BMetalPassCache.h"
#import "TegraGM20BMetalPassAttachments.h"
#include <objc/runtime.h>
#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <string_view>
#include "format_standin.h"
#include "objc_layout.h"
#include "xr.h"

namespace {

constexpr size_t kAttachments = 10;  // 8 colour, depth, stencil
// a compositor frame's passes, each its own shape (boot 21: 29-40 render targets a command buffer), kept to the next
constexpr size_t kEntries = 64;
// A shape no pass took for this many lookups is let go: a frame's passes take theirs within a few
constexpr uint64_t kIdleLookups = 4 * kEntries;
static_assert(kEntries <= 64, "SwitchMetalPassCache::bound has a bit an entry");

constexpr size_t kObjects = 8;

// The objects an instance of one of Metal's descriptor classes holds, in its ivars or its `_private` struct: a client's
// (a texture, resolve texture or visibility buffer), which a key names by its identity, or another, which must be nil
struct Objects {
    ptrdiff_t at[kObjects] = {};
    bool client[kObjects] = {};
    size_t count = 0;
};

// Where Metal's descriptor classes keep what a pass reads, from their ivars' names and encodings
struct Layout {
    bool ok = false;
    bool fastOk = false;
    bool hasVisResultType = false;
    Class descriptor = nil, array = nil, attachment[3] = {}, samples = nil, sample = nil, texture = nil, buffer = nil;
    Objects head, objects[3];  // the descriptor's but its two arrays, and each attachment kind's
    size_t descriptorBytes = 0, attachmentBytes[3] = {};
    ptrdiff_t attachmentsAt = 0, sampleBuffersAt = 0;  // in the descriptor
    ptrdiff_t visibilityAt = 0, rtWidthAt = 0, rtHeightAt = 0, rtArrayLenAt = 0, numSamplePosAt = 0, rateMapAt = 0,
              visResultTypeAt = 0;
    ptrdiff_t slotAt[kAttachments] = {};  // each attachment's object in the attachment array
    ptrdiff_t textureAt[3] = {};          // an attachment's texture in its object
    ptrdiff_t levelAt[3] = {}, sliceAt[3] = {}, depthPlaneAt[3] = {}, loadActionAt[3] = {}, storeActionAt[3] = {},
              resolveTextureAt[3] = {};
    ptrdiff_t clearColorAt = 0, clearDepthAt = 0, clearStencilAt = 0;
    ptrdiff_t samplesAt = 0, sampleBufferAt = 0;  // the sample buffer attachments in their array, a buffer in one
};

bool privateFields(Class cls, size_t instance, std::vector<gm20b::objc::Field> &fields, ptrdiff_t &base)
{
    Ivar ivar = class_getInstanceVariable(cls, "_private");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : nullptr;
    size_t size = 0;
    if (!type || !gm20b::objc::structFields(type, fields, size) || size_t(ivar_getOffset(ivar)) + size > instance)
        return false;
    base = ivar_getOffset(ivar);
    return true;
}

bool privateField(Class cls, const char *field, char kind, ptrdiff_t &at, size_t instance)
{
    std::vector<gm20b::objc::Field> fields;
    ptrdiff_t base = 0;
    if (!privateFields(cls, instance, fields, base))
        return false;
    const gm20b::objc::Field *f = gm20b::objc::field(fields, field, kind);
    if (!f)
        return false;
    at = base + ptrdiff_t(f->offset);
    return true;
}

bool fieldOffset(const std::vector<gm20b::objc::Field> &fields, ptrdiff_t base, const char *name, char kind,
                 size_t expectedSize, ptrdiff_t &at)
{
    const gm20b::objc::Field *f = gm20b::objc::field(fields, name, kind);
    if (!f || f->size != expectedSize)
        return false;
    at = base + ptrdiff_t(f->offset);
    return true;
}

bool objectsOf(Class cls, size_t instance, std::string_view skip0, std::string_view skip1, Objects &o)
{
    const auto add = [&](std::string_view name, ptrdiff_t at) {
        if (!name.empty() && name.front() == '_')
            name.remove_prefix(1);
        if ((!skip0.empty() && name == skip0) || (!skip1.empty() && name == skip1))
            return true;
        if (o.count == kObjects)
            return false;
        o.at[o.count] = at;
        o.client[o.count++] = name == "texture" || name == "resolveTexture" || name == "visibilityResultBuffer";
        return true;
    };
    for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        bool ok = true;
        for (unsigned i = 0; i < n && ok; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (type && type[0] == '@')
                ok = add(ivar_getName(ivars[i]), ivar_getOffset(ivars[i]));
        }
        free(ivars);
        if (!ok)
            return false;
    }
    std::vector<gm20b::objc::Field> fields;
    ptrdiff_t base = 0;
    if (!privateFields(cls, instance, fields, base))
        return false;
    for (const gm20b::objc::Field &f : fields)
        if (f.kind == '@' && !add(f.name, base + ptrdiff_t(f.offset)))
            return false;
    return true;
}

// Whether `object` holds no object but, where `clients`, its clients'
bool holdsOnly(const void *object, const Objects &o, bool clients)
{
    for (size_t i = 0; i < o.count; i++) {
        void *p = nullptr;
        memcpy(&p, static_cast<const uint8_t *>(object) + o.at[i], sizeof p);
        if (p && (!o.client[i] || !clients))
            return false;
    }
    return true;
}

bool ivarAt(Class cls, const char *name, ptrdiff_t &at)
{
    Ivar ivar = class_getInstanceVariable(cls, name);
    if (!ivar)
        return false;
    at = ivar_getOffset(ivar);
    return true;
}

Layout makeLayout()
{
    Layout l;
    @autoreleasepool {
        MTLRenderPassDescriptor *d = [MTLRenderPassDescriptor renderPassDescriptor];
        id kinds[3] = {d.colorAttachments[0], d.depthAttachment, d.stencilAttachment};
        id sample = d.sampleBufferAttachments[0];
        l.descriptor = object_getClass(d);
        l.descriptorBytes = class_getInstanceSize(l.descriptor);
        l.texture = [SwitchMetalTexture class];
        l.buffer = [SwitchMetalBuffer class];
        if (!privateField(l.descriptor, "attachments", '@', l.attachmentsAt, l.descriptorBytes) ||
            !privateField(l.descriptor, "sampleBufferAttachments", '@', l.sampleBuffersAt, l.descriptorBytes) ||
            !objectsOf(l.descriptor, l.descriptorBytes, "attachments", "sampleBufferAttachments", l.head) ||
            !holdsOnly((__bridge const void *)d, l.head, true))
            return l;
        void *array = nullptr;
        memcpy(&array, reinterpret_cast<const uint8_t *>((__bridge const void *)d) + l.attachmentsAt, sizeof array);
        if (!array)
            return l;
        l.array = object_getClass((__bridge id)array);
        ptrdiff_t colors = 0;
        if (!ivarAt(l.array, "_color_descriptors", colors) || !ivarAt(l.array, "_depth_descriptor", l.slotAt[8]) ||
            !ivarAt(l.array, "_stencil_descriptor", l.slotAt[9]))
            return l;
        for (size_t c = 0; c < 8; c++)
            l.slotAt[c] = colors + ptrdiff_t(c * sizeof(void *));
        for (size_t k = 0; k < 3; k++) {
            void *slot = nullptr;
            memcpy(&slot, static_cast<const uint8_t *>(array) + l.slotAt[k ? 7 + k : 0], sizeof slot);
            if (slot != (__bridge void *)kinds[k])
                return l;  // the array holds its attachments elsewhere than its ivars say
            l.attachment[k] = object_getClass(kinds[k]);
            l.attachmentBytes[k] = class_getInstanceSize(l.attachment[k]);
            if (!privateField(l.attachment[k], "texture", '@', l.textureAt[k], l.attachmentBytes[k]) ||
                !objectsOf(l.attachment[k], l.attachmentBytes[k], {}, {}, l.objects[k]) ||
                !holdsOnly(slot, l.objects[k], true))
                return l;
        }
        void *samples = nullptr, *first = nullptr;
        memcpy(&samples, reinterpret_cast<const uint8_t *>((__bridge const void *)d) + l.sampleBuffersAt,
               sizeof samples);
        if (!samples)
            return l;
        l.samples = object_getClass((__bridge id)samples);
        l.sample = object_getClass(sample);
        if (!ivarAt(l.samples, "_sampleDescriptors", l.samplesAt) ||
            !privateField(l.sample, "sampleBuffer", '@', l.sampleBufferAt, class_getInstanceSize(l.sample)))
            return l;
        memcpy(&first, static_cast<const uint8_t *>(samples) + l.samplesAt, sizeof first);
        if (first != (__bridge void *)sample)
            return l;
        l.ok = true;
        std::vector<gm20b::objc::Field> df;
        ptrdiff_t dBase = 0;
        bool fast = privateFields(l.descriptor, l.descriptorBytes, df, dBase) &&
                    fieldOffset(df, dBase, "visibilityResultBuffer", '@', sizeof(void *), l.visibilityAt) &&
                    fieldOffset(df, dBase, "renderTargetWidth", 'Q', sizeof(uint64_t), l.rtWidthAt) &&
                    fieldOffset(df, dBase, "renderTargetHeight", 'Q', sizeof(uint64_t), l.rtHeightAt) &&
                    fieldOffset(df, dBase, "renderTargetArrayLength", 'Q', sizeof(uint64_t), l.rtArrayLenAt) &&
                    fieldOffset(df, dBase, "numCustomSamplePositions", 'Q', sizeof(uint64_t), l.numSamplePosAt) &&
                    fieldOffset(df, dBase, "rasterizationRateMap", '@', sizeof(void *), l.rateMapAt);
        l.hasVisResultType = fieldOffset(df, dBase, "visibilityResultType", 'q', sizeof(int64_t), l.visResultTypeAt);
        for (size_t k = 0; k < 3 && fast; k++) {
            std::vector<gm20b::objc::Field> af;
            ptrdiff_t aBase = 0;
            fast = privateFields(l.attachment[k], l.attachmentBytes[k], af, aBase) &&
                   fieldOffset(af, aBase, "level", 'Q', sizeof(uint64_t), l.levelAt[k]) &&
                   fieldOffset(af, aBase, "slice", 'Q', sizeof(uint64_t), l.sliceAt[k]) &&
                   fieldOffset(af, aBase, "depthPlane", 'Q', sizeof(uint64_t), l.depthPlaneAt[k]) &&
                   fieldOffset(af, aBase, "loadAction", 'Q', sizeof(uint64_t), l.loadActionAt[k]) &&
                   fieldOffset(af, aBase, "storeAction", 'Q', sizeof(uint64_t), l.storeActionAt[k]) &&
                   fieldOffset(af, aBase, "resolveTexture", '@', sizeof(void *), l.resolveTextureAt[k]);
            if (fast && k == 0)
                fast = fieldOffset(af, aBase, "clearColor", '{', sizeof(MTLClearColor), l.clearColorAt);
            else if (fast && k == 1)
                fast = fieldOffset(af, aBase, "clearDepth", 'd', sizeof(double), l.clearDepthAt);
            else if (fast && k == 2)
                fast = fieldOffset(af, aBase, "clearStencil", 'I', sizeof(uint32_t), l.clearStencilAt);
        }
        l.fastOk = fast;
    }
    return l;
}

const Layout &layout()
{
    static const Layout l = [] {
        Layout made = makeLayout();
        if (!made.ok)
            os_log_error(
                gm20bLog(),
                "SwitchMetal: render pass descriptors' ivars are not where their encodings name them: each pass "
                "copies and reads its descriptor");
        return made;
    }();
    return l;
}

// Two independent lanes of 8 bytes, so the multiplies of one word do not wait on the other's
uint64_t hashBytes(const uint8_t *p, size_t n)
{
    uint64_t a = 0x9e3779b97f4a7c15ull ^ n, b = 0xc2b2ae3d27d4eb4full;
    size_t at = 0;
    for (; at + 16 <= n; at += 16) {
        uint64_t x, y;
        memcpy(&x, p + at, sizeof x);
        memcpy(&y, p + at + 8, sizeof y);
        a = (a ^ x) * 0xff51afd7ed558ccdull;
        b = (b ^ y) * 0xc4ceb9fe1a85ec53ull;
        a ^= a >> 32;
        b ^= b >> 29;
    }
    for (; at + 8 <= n; at += 8) {
        uint64_t x;
        memcpy(&x, p + at, sizeof x);
        a = (a ^ x) * 0xff51afd7ed558ccdull;
        a ^= a >> 32;
    }
    return a ^ (b * 0x9e3779b97f4a7c15ull);
}

// `object`'s objects where its key holds them (`out` at `object` past its class pointer): none as 0, a client's texture or
// buffer of this device as its identity; false where it holds anything else
bool keyObjects(const Layout &l, const uint8_t *object, const Objects &o, uint8_t *out)
{
    for (size_t i = 0; i < o.count; i++) {
        void *p = nullptr;
        memcpy(&p, object + o.at[i], sizeof p);
        uint64_t identity = 0;
        if (p) {
            const Class c = object_getClass((__bridge id)p);
            if (!o.client[i] || (c != l.texture && c != l.buffer))
                return false;
            __unsafe_unretained SwitchMetalObject *named = (__bridge SwitchMetalObject *)p;
            identity = named->_identity;
            if (!identity)
                return false;
        }
        memcpy(out + o.at[i] - ptrdiff_t(sizeof(void *)), &identity, sizeof identity);
    }
    return true;
}

}  // namespace

struct SwitchMetalPassCache {
    static constexpr size_t kIndexSize = 128;
    std::array<SwitchMetalPassEntry, kEntries> entries{};
    std::array<uint64_t, kEntries> hashes{}, used{};
    std::array<int8_t, kIndexSize> index{};
    uint64_t clock = 0, since = 0;  // since: the clock its last command buffer returned it at
    uint64_t bound =
        0;  // the entries whose copies name their textures: those its command buffer kept or gm20bPassBind named
    size_t keyBytes = 0, passes = 0, textures = 0;  // textures: the bound entries'

    SwitchMetalPassCache()
    {
        index.fill(-1);
    }

    ~SwitchMetalPassCache()
    {
        for (SwitchMetalPassEntry &e : entries)
            if (e.pass)
                CFRelease((__bridge CFTypeRef)e.pass);
    }

    void indexInsert(size_t entry, uint64_t hash)
    {
        size_t s = size_t(hash) & (kIndexSize - 1);
        while (index[s] >= 0)
            s = (s + 1) & (kIndexSize - 1);
        index[s] = int8_t(entry);
    }

    void indexRebuild()
    {
        index.fill(-1);
        for (size_t i = 0; i < kEntries; i++)
            if (entries[i].occupied)
                indexInsert(i, hashes[i]);
    }
};

namespace {

size_t texturesOf(const SwitchMetalPass &facts)
{
    size_t n = 0;
    for (const SwitchMetalPass::Color &c : facts.color)
        n += (c.texture != nil) + (c.resolve != nil);
    for (const SwitchMetalPass::Zeta &z : facts.zeta)
        n += z.texture != nil;
    return n + (facts.depthResolve != nil) + (facts.stencilResolve != nil);
}

// The client objects `e`'s copy holds, named again for its command buffer (each alive: that command buffer holds what its
// pass names) or let go: one message each, its attachments' objects read where gm20bPassKey reads them. Named again, a depth
// or stencil resolve is only one the pass resolves into, as the command buffer holds no other.
void name(const SwitchMetalPassEntry &e, bool named)
{
    const Layout &l = layout();
    const uint8_t *array = nullptr;
    memcpy(&array, reinterpret_cast<const uint8_t *>((__bridge const void *)e.pass) + l.attachmentsAt, sizeof array);
    const auto attachment = [&](size_t slot) {
        void *object = nullptr;
        memcpy(&object, array + l.slotAt[slot], sizeof object);
        return object;
    };
    for (unsigned c = 0; c < 8; c++)
        if (e.facts.color[c].texture)
            [(__bridge MTLRenderPassAttachmentDescriptor *)attachment(c)
                setTexture:named ? e.facts.color[c].texture : nil];
    for (unsigned i = 0; i < 2; i++) {
        if (e.facts.zeta[i].texture)
            [(__bridge MTLRenderPassAttachmentDescriptor *)attachment(8 + i)
                setTexture:named ? e.facts.zeta[i].texture : nil];
        __unsafe_unretained id resolve = i ? e.facts.stencilResolve : e.facts.depthResolve;
        if (named ? resolve != nil : e.zetaResolve[i] != nil)
            [(__bridge MTLRenderPassAttachmentDescriptor *)attachment(8 + i) setResolveTexture:named ? resolve : nil];
    }
    if (e.visibility)
        [e.pass setVisibilityResultBuffer:named ? e.visibility : nil];
}

void bind(SwitchMetalPassCache &c, size_t i)
{
    if (c.bound >> i & 1)
        return;
    name(c.entries[i], true);
    c.bound |= uint64_t(1) << i;
    c.textures += texturesOf(c.entries[i].facts);
}

// Let go by the bank. A copy its command buffer found goes on as that command buffer's pass: it names its textures again
// first.
CFTypeRef take(SwitchMetalPassCache &c, size_t i)
{
    SwitchMetalPassEntry &e = c.entries[i];
    CFTypeRef gone = nullptr;
    if (e.pass) {
        if (c.used[i] > c.since)
            bind(c, i);
        gone = (__bridge CFTypeRef)e.pass;
        if (c.bound >> i & 1)
            c.textures -= texturesOf(e.facts);
        c.bound &= ~(uint64_t(1) << i);
        e.pass = nil;
    }
    --c.passes;
    e.occupied = false;
    c.hashes[i] = 0;
    return gone;
}

void release(const CFTypeRef (&gone)[kEntries])
{
    for (CFTypeRef p : gone)
        if (p)
            CFRelease(p);
}

void dropIdle(SwitchMetalPassCache &c)
{
    CFTypeRef gone[kEntries] = {};
    bool dropped = false;
    for (size_t i = 0; i < kEntries; i++)
        if (c.entries[i].occupied && c.clock - c.used[i] > kIdleLookups) {
            gone[i] = take(c, i);
            dropped = true;
        }
    if (dropped)
        c.indexRebuild();
    release(gone);
}

template <typename T> T readPod(const uint8_t *base, ptrdiff_t at)
{
    T value;
    memcpy(&value, base + at, sizeof value);
    return value;
}

bool formatHasDepth(uint32_t fmt)
{
    return fmt == MTLPixelFormatDepth16Unorm || fmt == MTLPixelFormatDepth32Float ||
           fmt == MTLPixelFormatDepth32Float_Stencil8;
}

bool formatHasStencil(uint32_t fmt)
{
    return fmt == MTLPixelFormatStencil8 || fmt == MTLPixelFormatDepth32Float_Stencil8;
}

}  // namespace

bool gm20bPassReadFast(__unsafe_unretained SwitchMetalCommandBuffer *cb, __unsafe_unretained MTLRenderPassDescriptor *d,
                       __unsafe_unretained SwitchMetalRenderEncoder *e, SwitchMetalPass &facts)
{
    const Layout &l = layout();
    if (!l.fastOk)
        return false;
    const auto *base = reinterpret_cast<const uint8_t *>((__bridge const void *)d);
    if (readPod<void *>(base, l.rateMapAt) != nullptr || readPod<uint64_t>(base, l.numSamplePosAt) != 0 ||
        readPod<uint64_t>(base, l.rtArrayLenAt) > 1)
        return false;
    const auto *array = static_cast<const uint8_t *>(readPod<void *>(base, l.attachmentsAt));
    if (!array)
        return false;

    SwitchMetalPass out{};
    uint32_t formats[8] = {};
    uint32_t count = 0, zetaFmt = 0, colorSamples = 0;

    for (unsigned c = 0; c < 8; c++) {
        const auto *att = static_cast<const uint8_t *>(readPod<void *>(array, l.slotAt[c]));
        if (!att)
            continue;
        void *texPtr = readPod<void *>(att, l.textureAt[0]);
        if (!texPtr)
            continue;
        if (readPod<void *>(att, l.resolveTextureAt[0]) != nullptr)
            return false;
        if (readPod<uint64_t>(att, l.levelAt[0]) || readPod<uint64_t>(att, l.sliceAt[0]) ||
            readPod<uint64_t>(att, l.depthPlaneAt[0]))
            return false;
        __unsafe_unretained SwitchMetalTexture *x = (__bridge SwitchMetalTexture *)texPtr;
        const gm20b::Texture &raw = x->_raw;
        if (!x->_gm20bOk || raw.zeta || raw.planar || raw.ycbcr || raw.rotation || raw.blockW > 1 || raw.blockH > 1 ||
            raw.format == 263)
            return false;
        const bool standsIn = gm20bFormatTarget(x);
        if (!(raw.renderable || raw.shadowTarget || standsIn || gm20bWholeViewTarget(x)))
            return false;
        if (colorSamples && raw.samples != colorSamples)
            return false;
        colorSamples = raw.samples;
        MTLLoadAction load = MTLLoadAction(readPod<uint64_t>(att, l.loadActionAt[0]));
        MTLStoreAction store = MTLStoreAction(readPod<uint64_t>(att, l.storeActionAt[0]));
        MTLClearColor clear = readPod<MTLClearColor>(att, l.clearColorAt);
        if (raw.memoryless) {
            if (load == MTLLoadActionLoad) {
                load = MTLLoadActionClear;
                clear = MTLClearColorMake(0, 0, 0, 0);
            }
            if (store == MTLStoreActionStore)
                store = MTLStoreActionDontCare;
            else if (store == MTLStoreActionStoreAndMultisampleResolve)
                store = MTLStoreActionMultisampleResolve;
        }
        out.colorMask |= uint8_t(1u << c);
        out.color[c] = {(id<MTLTexture>)x, 0, 0, load, store, clear, nil, 0, 0};
        if (gm20b::xrForm(raw.format) != gm20b::XrForm::None && raw.comptags)
            out.compressed |= uint8_t(1u << c);
        formats[c] = raw.planarStandIn ? raw.planarStandIn->format
                     : standsIn        ? gm20b::formatStandIn(raw.format)
                                       : raw.format;
        count = c + 1;
    }

    const auto *dAtt = static_cast<const uint8_t *>(readPod<void *>(array, l.slotAt[8]));
    const auto *sAtt = static_cast<const uint8_t *>(readPod<void *>(array, l.slotAt[9]));
    void *dTexPtr = dAtt ? readPod<void *>(dAtt, l.textureAt[1]) : nullptr;
    void *sTexPtr = sAtt ? readPod<void *>(sAtt, l.textureAt[2]) : nullptr;
    out.zetaAspects = (dTexPtr ? 1u : 0u) | (sTexPtr ? 2u : 0u);
    MTLLoadAction dLoad = dAtt ? MTLLoadAction(readPod<uint64_t>(dAtt, l.loadActionAt[1])) : MTLLoadActionClear;
    MTLStoreAction dStore = dAtt ? MTLStoreAction(readPod<uint64_t>(dAtt, l.storeActionAt[1])) : MTLStoreActionDontCare;
    double clearDepth = dAtt ? readPod<double>(dAtt, l.clearDepthAt) : 1.0;
    MTLLoadAction sLoad = sAtt ? MTLLoadAction(readPod<uint64_t>(sAtt, l.loadActionAt[2])) : MTLLoadActionClear;
    MTLStoreAction sStore = sAtt ? MTLStoreAction(readPod<uint64_t>(sAtt, l.storeActionAt[2])) : MTLStoreActionDontCare;
    uint32_t clearStencil = sAtt ? readPod<uint32_t>(sAtt, l.clearStencilAt) : 0;

    __unsafe_unretained SwitchMetalTexture *dx = (__bridge SwitchMetalTexture *)dTexPtr;
    __unsafe_unretained SwitchMetalTexture *sx = (__bridge SwitchMetalTexture *)sTexPtr;
    if (dx || sx) {
        if ((dAtt && (readPod<void *>(dAtt, l.resolveTextureAt[1]) || readPod<uint64_t>(dAtt, l.levelAt[1]) ||
                      readPod<uint64_t>(dAtt, l.sliceAt[1]) || readPod<uint64_t>(dAtt, l.depthPlaneAt[1]))) ||
            (sAtt && (readPod<void *>(sAtt, l.resolveTextureAt[2]) || readPod<uint64_t>(sAtt, l.levelAt[2]) ||
                      readPod<uint64_t>(sAtt, l.sliceAt[2]) || readPod<uint64_t>(sAtt, l.depthPlaneAt[2]))))
            return false;
        if (dx && dStore == MTLStoreActionCustomSampleDepthStore)
            dStore = MTLStoreActionStore;
        if (dx && (!dx->_gm20bOk || !dx->_raw.zeta || dx->_raw.rotation || !formatHasDepth(dx->_raw.format)))
            return false;
        if (sx && (!sx->_gm20bOk || !sx->_raw.zeta || sx->_raw.rotation || !formatHasStencil(sx->_raw.format)))
            return false;
        if (dx && !sx && dx->_raw.format == MTLPixelFormatDepth32Float_Stencil8) {
            sx = dx;
            sLoad = MTLLoadActionLoad;
            sStore = MTLStoreActionStore;
        } else if (sx && !dx && sx->_raw.format == MTLPixelFormatDepth32Float_Stencil8) {
            dx = sx;
            dLoad = MTLLoadActionLoad;
            dStore = MTLStoreActionStore;
        }
        if (dx && sx && dx != sx)
            return false;
        __unsafe_unretained SwitchMetalTexture *zx = dx ? dx : sx;
        if (colorSamples && zx->_raw.samples != colorSamples)
            return false;
        if (zx->_raw.memoryless) {
            if (dx) {
                if (dLoad == MTLLoadActionLoad) {
                    dLoad = MTLLoadActionClear;
                    clearDepth = 0;
                }
                if (dStore == MTLStoreActionStore)
                    dStore = MTLStoreActionDontCare;
            }
            if (sx) {
                if (sLoad == MTLLoadActionLoad) {
                    sLoad = MTLLoadActionClear;
                    clearStencil = 0;
                }
                if (sStore == MTLStoreActionStore)
                    sStore = MTLStoreActionDontCare;
            }
        }
        out.depth = (id<MTLTexture>)zx;
        out.zeta[0] = {(id<MTLTexture>)dx, 0, 0, dLoad, dStore, false, 0};
        out.zeta[1] = {(id<MTLTexture>)sx, 0, 0, sLoad, sStore, false, 0};
        zetaFmt = zx->_raw.format;
        if (!colorSamples)
            colorSamples = zx->_raw.samples;
    }
    out.depthLoad = dLoad;
    out.stencilLoad = sLoad;
    out.clearDepth = clearDepth;
    out.clearStencil = clearStencil;
    out.width = NSUInteger(readPod<uint64_t>(base, l.rtWidthAt));
    out.height = NSUInteger(readPod<uint64_t>(base, l.rtHeightAt));
    out.layers = 1;

    for (uint8_t mask = out.colorMask; mask; mask &= uint8_t(mask - 1)) {
        __unsafe_unretained SwitchMetalTexture *x = (SwitchMetalTexture *)out.color[__builtin_ctz(mask)].texture;
        gm20bRetain(cb, x);
        if (x->_surface && !x->_gpuWrites.load(std::memory_order_relaxed))
            declareGpuWrites(x);
    }
    if (dx)
        gm20bRetain(cb, dx);
    if (sx && sx != dx)
        gm20bRetain(cb, sx);
    void *visPtr = readPod<void *>(base, l.visibilityAt);
    e->_visibility = (__bridge id<MTLBuffer>)visPtr;
    if (visPtr)
        gm20bRetain(cb, e->_visibility);
    e->_visibilityAccumulate = l.hasVisResultType && readPod<int64_t>(base, l.visResultTypeAt) != 0;
    std::copy(std::begin(formats), std::end(formats), e->_formats);
    e->_count = count;
    e->_zeta = zetaFmt;
    e->_samples = std::max(colorSamples, 1u);
    e->_turn = 0;
    facts = out;
    return true;
}

bool gm20bPassKey(__unsafe_unretained MTLRenderPassDescriptor *d, std::vector<uint8_t> &key, uint64_t &hash,
                  bool *hasCounters)
{
    if (hasCounters)
        *hasCounters = false;
    const Layout &l = layout();
    if (!l.ok || object_getClass(d) != l.descriptor)
        return false;
    const auto *base = reinterpret_cast<const uint8_t *>((__bridge const void *)d);
    void *samples = nullptr, *array = nullptr;
    memcpy(&samples, base + l.sampleBuffersAt, sizeof samples);
    memcpy(&array, base + l.attachmentsAt, sizeof array);
    if (!array || object_getClass((__bridge id)array) != l.array)
        return false;
    if (samples) {
        if (object_getClass((__bridge id)samples) != l.samples)
            return false;
        for (size_t i = 0; i < 4; i++) {
            void *sample = nullptr, *buffer = nullptr;
            memcpy(&sample, static_cast<const uint8_t *>(samples) + l.samplesAt + ptrdiff_t(i * sizeof sample),
                   sizeof sample);
            if (!sample)
                continue;
            if (object_getClass((__bridge id)sample) != l.sample)
                return false;
            memcpy(&buffer, static_cast<const uint8_t *>(sample) + l.sampleBufferAt, sizeof buffer);
            if (buffer) {
                if (hasCounters)
                    *hasCounters = true;
                return false;
            }
        }
    }
    // the mask of the attachments that have a texture, the descriptor's bytes, then each of those attachments' bytes:
    // an attachment with no texture is none, whatever else it was given. Sized before it is written, so a key of the
    // last one's length is written in place.
    const size_t head = l.descriptorBytes - sizeof(void *), headPadded = (head + 7) & ~size_t(7);
    const uint8_t *attachments[kAttachments] = {};
    size_t bytes = sizeof(uint64_t) + headPadded;
    uint64_t present = 0;
    for (size_t slot = 0; slot < kAttachments; slot++) {
        const size_t kind = slot < 8 ? 0 : slot - 7;
        void *object = nullptr, *texture = nullptr;
        memcpy(&object, static_cast<const uint8_t *>(array) + l.slotAt[slot], sizeof object);
        if (!object)
            continue;
        if (object_getClass((__bridge id)object) != l.attachment[kind])
            return false;
        memcpy(&texture, static_cast<const uint8_t *>(object) + l.textureAt[kind], sizeof texture);
        if (!texture) {
            if (!holdsOnly(object, l.objects[kind], false))
                return false;  // a resolve texture with no texture, which a kept copy would hold past its command buffer
            continue;
        }
        present |= uint64_t(1) << slot;
        attachments[slot] = static_cast<const uint8_t *>(object);
        bytes += (l.attachmentBytes[kind] - sizeof(void *) + 7) & ~size_t(7);
    }
    key.resize(bytes);
    uint8_t *out = key.data();
    memcpy(out, &present, sizeof present);
    out += sizeof present;
    memcpy(out, base + sizeof(void *), head);
    // the arrays' own addresses are no content
    memset(out + l.attachmentsAt - sizeof(void *), 0, sizeof(void *));
    memset(out + l.sampleBuffersAt - sizeof(void *), 0, sizeof(void *));
    if (headPadded > head)
        memset(out + head, 0, headPadded - head);
    if (!keyObjects(l, base, l.head, out))
        return false;
    out += headPadded;
    for (uint64_t mask = present; mask; mask &= mask - 1) {
        const size_t slot = size_t(__builtin_ctzll(mask));
        const size_t kind = slot < 8 ? 0 : slot - 7;
        const size_t taken = l.attachmentBytes[kind] - sizeof(void *), padded = (taken + 7) & ~size_t(7);
        memcpy(out, attachments[slot] + sizeof(void *), taken);
        if (padded > taken)
            memset(out + taken, 0, padded - taken);
        if (!keyObjects(l, attachments[slot], l.objects[kind], out))
            return false;
        out += padded;
    }
    hash = hashBytes(key.data(), key.size());
    return true;
}

SwitchMetalPassEntry *gm20bPassFind(__unsafe_unretained SwitchMetalCommandBuffer *cb, const std::vector<uint8_t> &key,
                                    uint64_t hash)
{
    SwitchMetalPassCache &c = *cb->_passCache;
    if (++c.clock % kEntries == 0)
        dropIdle(c);
    size_t s = size_t(hash) & (SwitchMetalPassCache::kIndexSize - 1);
    while (c.index[s] >= 0) {
        const size_t i = size_t(c.index[s]);
        if (c.hashes[i] == hash && c.entries[i].key.size() == key.size() &&
            memcmp(c.entries[i].key.data(), key.data(), key.size()) == 0) {
            c.used[i] = c.clock;
            return &c.entries[i];
        }
        s = (s + 1) & (SwitchMetalPassCache::kIndexSize - 1);
    }
    return nullptr;
}

void gm20bPassKeep(__unsafe_unretained SwitchMetalCommandBuffer *cb, const std::vector<uint8_t> &key, uint64_t hash,
                   __unsafe_unretained MTLRenderPassDescriptor *copy, const SwitchMetalPass &facts,
                   __unsafe_unretained const SwitchMetalRenderEncoder *e)
{
    SwitchMetalPassCache &c = *cb->_passCache;
    size_t at = 0;
    for (size_t i = 0; i < kEntries; i++) {
        if (!c.entries[i].occupied) {
            at = i;
            break;
        }
        if (c.used[i] < c.used[at])
            at = i;
    }
    SwitchMetalPassEntry *slot = &c.entries[at];
    const bool evicted = slot->occupied;
    CFTypeRef gone = evicted ? take(c, at) : nullptr;
    slot->occupied = true;
    slot->pass = copy ? (__bridge MTLRenderPassDescriptor *)CFBridgingRetain(copy) : nil;
    slot->facts = facts;
    uint8_t colorMask = 0;
    bool hasResolve = facts.depthResolve != nil || facts.stencilResolve != nil;
    bool hasXr = false;
    for (unsigned i = 0; i < 8; i++) {
        __unsafe_unretained SwitchMetalTexture *x = (SwitchMetalTexture *)facts.color[i].texture;
        if (!x)
            continue;
        colorMask |= uint8_t(1u << i);
        if (facts.color[i].resolve)
            hasResolve = true;
        if (x->_gm20bOk && gm20b::xrForm(x->_raw.format) != gm20b::XrForm::None)
            hasXr = true;
    }
    slot->facts.colorMask = colorMask;
    slot->colorMask = colorMask;
    slot->hasZeta = facts.zeta[0].texture != nil || facts.zeta[1].texture != nil;
    slot->hasResolve = hasResolve;
    slot->hasXr = hasXr;
    slot->visibilityAccumulate = e->_visibilityAccumulate;
    std::copy(std::begin(e->_formats), std::end(e->_formats), slot->formats.begin());
    slot->count = e->_count;
    slot->zeta = e->_zeta;
    slot->samples = e->_samples;
    slot->turn = e->_turn;
    if (copy) {
        slot->visibility = copy.visibilityResultBuffer;
        slot->zetaResolve[0] = copy.depthAttachment.resolveTexture;
        slot->zetaResolve[1] = copy.stencilAttachment.resolveTexture;
    } else {
        slot->visibility = e->_visibility;
        slot->zetaResolve[0] = nil;
        slot->zetaResolve[1] = nil;
    }
    c.keyBytes -= slot->key.capacity();
    slot->key = key;
    c.keyBytes += slot->key.capacity();
    c.hashes[at] = hash;
    c.used[at] = c.clock;
    ++c.passes;
    if (copy) {
        c.bound |= uint64_t(1) << at;
        c.textures += texturesOf(facts);
    }
    if (evicted)
        c.indexRebuild();
    else
        c.indexInsert(at, hash);
    if (gone)
        CFRelease(gone);
}

void SwitchMetalPassCacheDelete::operator()(SwitchMetalPassCache *cache) const
{
    delete cache;
}

SwitchMetalPassCachePtr gm20bNewPassCache()
{
    return SwitchMetalPassCachePtr(new SwitchMetalPassCache);
}

void gm20bPassCacheUnbind(SwitchMetalPassCache *cache)
{
    if (!cache)
        return;
    for (uint64_t bound = cache->bound; bound; bound &= bound - 1)
        name(cache->entries[size_t(__builtin_ctzll(bound))], false);
    cache->bound = 0;
    cache->textures = 0;
    cache->since = cache->clock;
}

void gm20bPassBind(__unsafe_unretained SwitchMetalCommandBuffer *cb, __unsafe_unretained MTLRenderPassDescriptor *pass)
{
    SwitchMetalPassCache *c = cb->_passCache.get();
    if (!c || !pass)
        return;
    for (size_t i = 0; i < kEntries; i++)
        if (c->entries[i].pass == pass) {
            bind(*c, i);
            return;
        }
}

SwitchMetalPassTrim gm20bPassCacheHeld(const SwitchMetalPassCache *cache)
{
    return cache ? SwitchMetalPassTrim{cache->passes, cache->textures} : SwitchMetalPassTrim{};
}

SwitchMetalPassTrim gm20bPassCacheTrim(SwitchMetalPassCache *cache)
{
    const SwitchMetalPassTrim held = gm20bPassCacheHeld(cache);
    if (cache) {
        CFTypeRef gone[kEntries] = {};
        for (size_t i = 0; i < kEntries; i++)
            if (cache->entries[i].occupied)
                gone[i] = take(*cache, i);
        cache->index.fill(-1);
        release(gone);
    }
    return held;
}

size_t gm20bPassCacheBytes(const SwitchMetalPassCache *cache)
{
    return cache ? sizeof *cache + cache->keyBytes : 0;
}
