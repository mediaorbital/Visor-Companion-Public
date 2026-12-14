#pragma once

// macOS counterpart of windows_libusb_channel.h. Same contract; libusb-1.0 instead of libusb-win32.

#include "device/bulk_channel.h"
#include "device/windows_libusb_channel.h"  // ChannelOpenResult

#include <string>

namespace visor::device {

bool pin_macos_usb_target(const std::string& expected_serial);

ChannelOpenResult open_macos_libusb_channel(unsigned vendor_id = 0x2ca3,
                                            unsigned product_id = 0x0020,
                                            int interface_number = -1,
                                            int timeout_ms = 12000,
                                            const std::string& expected_serial = {});

}  // namespace visor::device
