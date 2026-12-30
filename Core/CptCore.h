#ifndef CPT_CORE_H
#define CPT_CORE_H
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
/* All returned strings belong to Rust. Free exactly once with cpt_free. */
char *cpt_validate(const uint8_t *bytes, size_t len);
char *cpt_review(const uint8_t *bytes, size_t len);
char *cpt_parse_dsl(const uint8_t *bytes, size_t len);
void cpt_free(char *value);
double cpt_map(uint16_t unit, double origin, double span);
double cpt_delta(const uint8_t *before, const uint8_t *after, size_t len);
bool cpt_has_content(const uint8_t *ptr, size_t len);
uint32_t cpt_moving_tile_mask(
    const uint8_t *a,
    const uint8_t *b,
    size_t len,
    size_t w,
    size_t h,
    const uint64_t *skip_mask4,
    size_t menu_bar_y,
    uint64_t *out_mask4
);
bool cpt_same_patch(const uint8_t *a, const uint8_t *b, size_t len, bool strict);
#include <zlib.h>
#include <string.h>
static inline int cpt_gunzip(const uint8_t *input, unsigned int n, uint8_t *output, unsigned int cap) {
    z_stream z;
    memset(&z, 0, sizeof(z));
    z.next_in = (Bytef *)input;
    z.avail_in = n;
    z.next_out = output;
    z.avail_out = cap;
    if (inflateInit2(&z, 15 + 32) != Z_OK) return -1;
    int status = inflate(&z, Z_FINISH);
    inflateEnd(&z);
    return status == Z_STREAM_END ? (int)z.total_out : -1;
}

#include <IOKit/hidsystem/IOHIDLib.h>
#include <mach/mach_init.h>
#include <mach/message.h>
#include <os/lock.h>
#include <dlfcn.h>

static inline void *cpt_iokit_handle(void) {
    return dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
}

static inline bool cpt_validate_iog_coord(double v, int16_t *out) {
    if (!(v == v) || v < -32768.0 || v > 32767.0) {
        return false;
    }
    *out = (int16_t)v;
    return true;
}

static inline bool CptHIDHasAccess(void) {
    void *h = cpt_iokit_handle();
    if (!h) return false;
    typedef IOHIDAccessType (*CptCheckAccessFn)(IOHIDRequestType);
    CptCheckAccessFn checkFn = (CptCheckAccessFn)dlsym(h, "IOHIDCheckAccess");
    if (!checkFn) return false;
    return checkFn(kIOHIDRequestTypePostEvent) == kIOHIDAccessTypeGranted;
}

static inline kern_return_t cpt_hid_open_connection(
    CFMutableDictionaryRef (*matchingFn)(const char *),
    io_service_t (*getServiceFn)(mach_port_t, CFDictionaryRef),
    kern_return_t (*openFn)(io_service_t, task_port_t, uint32_t, io_connect_t *),
    kern_return_t (*releaseFn)(io_object_t),
    mach_port_t mainPort,
    io_connect_t *outConnect
) {
    CFMutableDictionaryRef matching = matchingFn("IOHIDSystem");
    if (!matching) return KERN_FAILURE;
    io_service_t service = getServiceFn(mainPort, matching);
    if (!service) return KERN_FAILURE;

    io_connect_t connect = MACH_PORT_NULL;
    kern_return_t kr = openFn(service, mach_task_self(), kIOHIDParamConnectType, &connect);
    releaseFn(service);
    if (kr != KERN_SUCCESS || connect == MACH_PORT_NULL) {
        return kr != KERN_SUCCESS ? kr : KERN_FAILURE;
    }
    *outConnect = connect;
    return KERN_SUCCESS;
}

static inline kern_return_t CptHIDPostEvent(
    uint32_t eventType,
    double x,
    double y,
    bool hasLocation,
    uint32_t flags,
    uint16_t keyCode,
    uint8_t buttonNumber,
    int32_t clickState,
    int32_t scrollDeltaY,
    int32_t scrollDeltaX
) {
    IOGPoint location = { 0, 0 };
    if (hasLocation) {
        int16_t lx = 0;
        int16_t ly = 0;
        if (!cpt_validate_iog_coord(x, &lx) || !cpt_validate_iog_coord(y, &ly)) {
            return KERN_INVALID_ARGUMENT;
        }
        location.x = lx;
        location.y = ly;
    }

    void *h = cpt_iokit_handle();
    if (!h) return KERN_FAILURE;

    typedef IOHIDAccessType (*CptCheckAccessFn)(IOHIDRequestType);
    typedef CFMutableDictionaryRef (*CptMatchingFn)(const char *);
    typedef io_service_t (*CptGetServiceFn)(mach_port_t, CFDictionaryRef);
    typedef kern_return_t (*CptOpenFn)(io_service_t, task_port_t, uint32_t, io_connect_t *);
    typedef kern_return_t (*CptCloseFn)(io_connect_t);
    typedef kern_return_t (*CptReleaseFn)(io_object_t);
    typedef kern_return_t (*CptPostFn)(io_connect_t, UInt32, IOGPoint, const NXEventData *, UInt32, IOOptionBits, IOOptionBits);

    CptCheckAccessFn checkFn = (CptCheckAccessFn)dlsym(h, "IOHIDCheckAccess");
    if (checkFn && checkFn(kIOHIDRequestTypePostEvent) != kIOHIDAccessTypeGranted) {
        return KERN_NO_ACCESS;
    }

    CptMatchingFn matchingFn = (CptMatchingFn)dlsym(h, "IOServiceMatching");
    CptGetServiceFn getServiceFn = (CptGetServiceFn)dlsym(h, "IOServiceGetMatchingService");
    CptOpenFn openFn = (CptOpenFn)dlsym(h, "IOServiceOpen");
    CptCloseFn closeFn = (CptCloseFn)dlsym(h, "IOServiceClose");
    CptReleaseFn releaseFn = (CptReleaseFn)dlsym(h, "IOObjectRelease");
    CptPostFn postFn = (CptPostFn)dlsym(h, "IOHIDPostEvent");
    const mach_port_t *mainPortPtr = (const mach_port_t *)dlsym(h, "kIOMainPortDefault");
    mach_port_t mainPort = mainPortPtr ? *mainPortPtr : MACH_PORT_NULL;

    if (!matchingFn || !getServiceFn || !openFn || !closeFn || !releaseFn || !postFn) {
        return KERN_FAILURE;
    }

    NXEventData ev;
    memset(&ev, 0, sizeof(ev));

    switch (eventType) {
        case NX_KEYDOWN:
        case NX_KEYUP:
            ev.key.keyCode = keyCode;
            ev.key.charSet = NX_ASCIISET;
            ev.key.origCharSet = NX_ASCIISET;
            break;
        case NX_FLAGSCHANGED:
            ev.key.keyCode = keyCode;
            break;
        case NX_LMOUSEDOWN:
        case NX_LMOUSEUP:
        case NX_RMOUSEDOWN:
        case NX_RMOUSEUP:
        case NX_LMOUSEDRAGGED:
        case NX_RMOUSEDRAGGED:
        case NX_OMOUSEDOWN:
        case NX_OMOUSEUP:
        case NX_OMOUSEDRAGGED:
            ev.mouse.click = clickState > 0 ? clickState : 1;
            ev.mouse.buttonNumber = buttonNumber;
            ev.mouse.subType = NX_SUBTYPE_DEFAULT;
            ev.mouse.pressure = (eventType == NX_LMOUSEDOWN || eventType == NX_RMOUSEDOWN ||
                                 eventType == NX_OMOUSEDOWN || eventType == NX_LMOUSEDRAGGED ||
                                 eventType == NX_RMOUSEDRAGGED || eventType == NX_OMOUSEDRAGGED) ? 255 : 0;
            break;
        case NX_MOUSEMOVED:
            ev.mouseMove.subType = NX_SUBTYPE_DEFAULT;
            break;
        case NX_SCROLLWHEELMOVED:
            ev.scrollWheel.deltaAxis1 = (SInt16)(scrollDeltaY / 10);
            ev.scrollWheel.deltaAxis2 = (SInt16)(scrollDeltaX / 10);
            ev.scrollWheel.pointDeltaAxis1 = scrollDeltaY;
            ev.scrollWheel.pointDeltaAxis2 = scrollDeltaX;
            ev.scrollWheel.fixedDeltaAxis1 = (SInt32)((uint32_t)scrollDeltaY << 16);
            ev.scrollWheel.fixedDeltaAxis2 = (SInt32)((uint32_t)scrollDeltaX << 16);
            break;
        default:
            break;
    }

    IOOptionBits options = hasLocation ? kIOHIDSetCursorPosition : 0;
    if (eventType == NX_FLAGSCHANGED) {
        options |= kIOHIDSetGlobalEventFlags;
    }

    static os_unfair_lock cpt_hid_lock = OS_UNFAIR_LOCK_INIT;
    static io_connect_t cpt_hid_connect = MACH_PORT_NULL;

    os_unfair_lock_lock(&cpt_hid_lock);
    kern_return_t kr = KERN_SUCCESS;
    if (cpt_hid_connect == MACH_PORT_NULL) {
        kr = cpt_hid_open_connection(matchingFn, getServiceFn, openFn, releaseFn, mainPort, &cpt_hid_connect);
        if (kr != KERN_SUCCESS) {
            cpt_hid_connect = MACH_PORT_NULL;
            os_unfair_lock_unlock(&cpt_hid_lock);
            return kr;
        }
    }

    kr = postFn(cpt_hid_connect, eventType, location, &ev, kNXEventDataVersion, (IOOptionBits)flags, options);
    if (kr == (kern_return_t)MACH_SEND_INVALID_DEST || kr == KERN_INVALID_ARGUMENT) {
        if (cpt_hid_connect != MACH_PORT_NULL) {
            closeFn(cpt_hid_connect);
            cpt_hid_connect = MACH_PORT_NULL;
        }
        kern_return_t reopenKr = cpt_hid_open_connection(matchingFn, getServiceFn, openFn, releaseFn, mainPort, &cpt_hid_connect);
        if (reopenKr == KERN_SUCCESS) {
            kr = postFn(cpt_hid_connect, eventType, location, &ev, kNXEventDataVersion, (IOOptionBits)flags, options);
        } else {
            cpt_hid_connect = MACH_PORT_NULL;
            kr = reopenKr;
        }
    }
    os_unfair_lock_unlock(&cpt_hid_lock);
    return kr;
}
#endif
