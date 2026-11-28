// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <libkern/c++/OSDictionary.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSSymbol.h>
#include <os/log.h>
#include "../../kits/SwitchRefusal/SwitchRefusal.h"
#include "SwitchPower.h"

extern "C" __attribute__((weak)) void switch_gpu_cltm_ceiling_pct(unsigned int percent)
{
    (void)percent;
}

// NOLINTNEXTLINE(misc-use-internal-linkage): OSDefineMetaClassAndStructors needs external linkage
class AppleDieTempController : public IOService {
    // NOLINTNEXTLINE(misc-explicit-constructor): IOKit's structors macro declares the metaclass constructor
    OSDeclareDefaultStructors(AppleDieTempController);
    uint32_t gpuPercent = 100u;
    uint32_t cpuPercent = 100u;

public:
    bool start(IOService *provider) override;
    IOReturn setProperties(OSObject *properties) override;
#if DEVELOPMENT || DEBUG
    void readPercent(uint32_t *gpu, uint32_t *cpu) const
    {
        if (gpu)
            *gpu = __atomic_load_n(&gpuPercent, __ATOMIC_RELAXED);
        if (cpu)
            *cpu = __atomic_load_n(&cpuPercent, __ATOMIC_RELAXED);
    }
#endif
};

OSDefineMetaClassAndStructors(AppleDieTempController, IOService);
#if DEVELOPMENT || DEBUG
static AppleDieTempController *gCltmController;
#endif

bool AppleDieTempController::start(IOService *provider)
{
    if (!IOService::start(provider))
        return false;
    setProperty("NativeSandboxGrantProcess", "thermalmonitord");
    setProperty("GPUMaxPower", 100u, 32);
    registerService();
    return true;
}

IOReturn AppleDieTempController::setProperties(OSObject *properties)
{
    const OSDictionary *dict = OSDynamicCast(OSDictionary, properties);
    if (!dict || !dict->getCount()) {
        switch_refusal("AppleDieTempController", "not a dictionary", "setProperties without mitigation values");
        return kIOReturnBadArgument;
    }
    OSCollectionIterator *keys = OSCollectionIterator::withCollection(dict);
    if (!keys)
        return kIOReturnNoMemory;
    IOReturn result = kIOReturnSuccess;
    while (const OSSymbol *key = OSDynamicCast(OSSymbol, keys->getNextObject())) {
        OSNumber *value = OSDynamicCast(OSNumber, dict->getObject(key));
        if (!value) {
            result = kIOReturnBadArgument;
            continue;
        }
        setProperty(key, value);
        if (key->isEqualTo("GPUMaxPower")) {
            uint32_t pct = value->unsigned32BitValue();
            if (pct > 100u)
                pct = 100u;
            if (__atomic_exchange_n(&gpuPercent, pct, __ATOMIC_RELAXED) != pct) {
                switch_gpu_cltm_ceiling_pct(pct);
                os_log(OS_LOG_DEFAULT, "AppleDieTempController: thermalmonitord GPUMaxPower %u%%", pct);
            }
        } else if (key->isEqualTo("CPUMaxPower")) {
            uint32_t pct = value->unsigned32BitValue();
            if (pct > 100u)
                pct = 100u;
            if (__atomic_exchange_n(&cpuPercent, pct, __ATOMIC_RELAXED) != pct) {
                const uint32_t share = pct < 100u ? (pct * 0x10000u) / 100u : 0x10000u;
                (void)switch_perf_cltm_ceiling(share);
                os_log(OS_LOG_DEFAULT, "AppleDieTempController: thermalmonitord CPUMaxPower %u%%", pct);
            }
        }
    }
    keys->release();
    return result;
}

extern "C" int switch_cltm_bridge_start(void)
{
    static bool started;
    if (started)
        return 0;
    IOService *resources = IOService::getResourceService();
    AppleDieTempController *controller = OSTypeAlloc(AppleDieTempController);
    if (!resources || !controller || !controller->init() || !controller->attach(resources)) {
        OSSafeReleaseNULL(controller);
        IOLog("SwitchCltmBridge: AppleDieTempController not published\n");
        return -1;
    }
    if (!controller->start(resources)) {
        controller->detach(resources);
        controller->release();
        IOLog("SwitchCltmBridge: AppleDieTempController did not start\n");
        return -1;
    }
#if DEVELOPMENT || DEBUG
    __atomic_store_n(&gCltmController, controller, __ATOMIC_RELEASE);
#endif
    controller->release();
    started = true;
    return 0;
}

#if DEVELOPMENT || DEBUG
extern "C" bool switch_cltm_bridge_ready(uint32_t *gpu_pct, uint32_t *cpu_pct)
{
    const AppleDieTempController *controller = __atomic_load_n(&gCltmController, __ATOMIC_ACQUIRE);
    if (!controller)
        return false;
    controller->readPercent(gpu_pct, cpu_pct);
    return true;
}
#endif
