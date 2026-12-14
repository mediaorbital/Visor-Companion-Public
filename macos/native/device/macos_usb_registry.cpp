#include "device/macos_usb_registry.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include <cstdio>

namespace visor::device {
namespace {

bool number_property(io_service_t service, const char* key, unsigned long long& value) {
    const auto name = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingASCII);
    if (!name) return false;
    const auto property = IORegistryEntryCreateCFProperty(service, name, kCFAllocatorDefault, 0);
    CFRelease(name);
    if (!property) return false;
    bool ok = false;
    if (CFGetTypeID(property) == CFNumberGetTypeID()) {
        long long number = 0;
        ok = CFNumberGetValue(static_cast<CFNumberRef>(property), kCFNumberLongLongType, &number) &&
             number >= 0;
        if (ok) value = static_cast<unsigned long long>(number);
    }
    CFRelease(property);
    return ok;
}

bool string_property(io_service_t service, const char* key, std::string& value) {
    const auto name = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingASCII);
    if (!name) return false;
    const auto property = IORegistryEntryCreateCFProperty(service, name, kCFAllocatorDefault, 0);
    CFRelease(name);
    if (!property) return false;
    bool ok = false;
    if (CFGetTypeID(property) == CFStringGetTypeID()) {
        char buffer[160]{};
        // ASCII only: like the Windows parent reader, a non-ASCII serial is treated as missing.
        ok = CFStringGetCString(static_cast<CFStringRef>(property), buffer, sizeof(buffer),
                                kCFStringEncodingASCII);
        if (ok) value = buffer;
    }
    CFRelease(property);
    return ok;
}

}  // namespace

MacUsbParentList mac_usb_parents(unsigned vendor_id, unsigned product_id) {
    MacUsbParentList result;
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    if (!matching) {
        result.error = "macOS USB registry matching could not be created.";
        return result;
    }
    const int vendor = static_cast<int>(vendor_id), product = static_cast<int>(product_id);
    const auto vendor_number = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &vendor);
    const auto product_number = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &product);
    CFDictionarySetValue(matching, CFSTR("idVendor"), vendor_number);
    CFDictionarySetValue(matching, CFSTR("idProduct"), product_number);
    CFRelease(vendor_number);
    CFRelease(product_number);

    io_iterator_t iterator = IO_OBJECT_NULL;
    // IOServiceGetMatchingServices consumes the matching dictionary.
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) {
        result.error = "macOS USB registry enumeration failed.";
        return result;
    }
    for (io_service_t service = IOIteratorNext(iterator); service; service = IOIteratorNext(iterator)) {
        unsigned long long location = 0, address = 0;
        const bool located = number_property(service, "locationID", location);
        const bool addressed = number_property(service, "kUSBAddress", address) ||
                               number_property(service, "USB Address", address);
        MacUsbParent parent;
        if (!string_property(service, "kUSBSerialNumberString", parent.serial))
            string_property(service, "USB Serial Number", parent.serial);
        IOObjectRelease(service);
        if (!located || !addressed || location > 0xffffffffULL || address > 127) {
            result.error = "macOS USB parent identity could not be read.";
            break;
        }
        char instance[64]{};
        std::snprintf(instance, sizeof(instance), "location:%08llx/address:%llu", location, address);
        parent.instance = instance;
        parent.bus = static_cast<unsigned>(location >> 24);
        parent.address = static_cast<unsigned>(address);
        if (result.parents.size() >= 64) {
            result.error = "macOS USB parent enumeration exceeded its bound.";
            break;
        }
        result.parents.push_back(std::move(parent));
    }
    IOObjectRelease(iterator);
    return result;
}

int mac_usb_control_interfaces(unsigned vendor_id, unsigned product_id) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostInterface");
    if (!matching) return -1;
    const int values[] = {static_cast<int>(vendor_id), static_cast<int>(product_id), 0xff, 0x43, 0x01};
    const CFStringRef keys[] = {CFSTR("idVendor"), CFSTR("idProduct"), CFSTR("bInterfaceClass"),
                                CFSTR("bInterfaceSubClass"), CFSTR("bInterfaceProtocol")};
    for (int index = 0; index < 5; ++index) {
        const auto number = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &values[index]);
        CFDictionarySetValue(matching, keys[index], number);
        CFRelease(number);
    }
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) != KERN_SUCCESS) return -1;
    int count = 0;
    for (io_service_t service = IOIteratorNext(iterator); service; service = IOIteratorNext(iterator)) {
        IOObjectRelease(service);
        if (++count > 64) break;
    }
    IOObjectRelease(iterator);
    return count;
}

}  // namespace visor::device
