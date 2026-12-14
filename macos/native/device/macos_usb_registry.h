#pragma once

// macOS counterpart of the SetupAPI parent enumeration used on Windows.
// Reads the IORegistry only: it never opens, claims or sends anything to a device.

#include <string>
#include <vector>

namespace visor::device {

struct MacUsbParent {
    std::string instance;   // "location:<hex locationID>/address:<n>", stable while the device stays attached
    std::string serial;     // iSerialNumber string as macOS cached it; empty if unavailable or non-ASCII
    unsigned bus = 0;       // locationID >> 24, the value libusb reports as the bus number
    unsigned address = 0;   // USB device address, the value libusb reports as the device address
};

struct MacUsbParentList {
    std::vector<MacUsbParent> parents;
    std::string error;
};

// Physical USB devices with the given vendor/product IDs. A composite device is one entry.
MacUsbParentList mac_usb_parents(unsigned vendor_id, unsigned product_id);

// Number of vendor control functions (class ff, subclass 43, protocol 01) the IORegistry lists
// for these IDs, or -1 when the registry cannot be read. Read-only, like mac_usb_parents.
int mac_usb_control_interfaces(unsigned vendor_id, unsigned product_id);

}  // namespace visor::device
