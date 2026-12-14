// macOS port of windows_libusb_channel.cpp, part 1 of 3 (platform layer).
// Generated into macos_libusb_channel.cpp by tools/port_channel.py; edit this file, not the output.
//
// What changed against Windows, and nothing else:
//   - libusb-win32 (0.1 API) -> libusb-1.0, through the small 0.1-style shims below, so the
//     dispatcher (part 2) is the Windows code unchanged.
//   - SetupAPI parent enumeration -> IORegistry (macos_usb_registry.cpp), read-only like SetupAPI.
//   - BCrypt MD5 -> CommonCrypto.
//   - Descriptor walking uses libusb_get_config_descriptor instead of libusb-0.1's cached tree.
//   - The libusb device must also be the registry parent (same bus and address), because macOS
//     has no per-interface "composite alias" devices to compare by serial alone.

#include "device/macos_libusb_channel.h"
#include "device/macos_usb_registry.h"
#include "device/dji_upload_progress.h"
#include "device/product_serial.h"

#include "device/duml_codec.h"
#include "device/duml_dispatcher.h"
#include "device/duml_log_reassembler.h"
#include "device/dji_file_transfer.h"
#include "device/dji_file_transfer_protocol.h"
#include "device/usb_presence.h"
#include "device/managed_usb_descriptor.h"
#include "device/duml_response_stream.h"
#include "device/usb_target_identity.h"
#include "device/usb_target_binding.h"
#include "device/stock_duml_identity.h"
#include "device/stock_bootstrap.h"

#include <libusb.h>
#define COMMON_DIGEST_FOR_OPENSSL
#include <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <filesystem>
#include <fstream>
#include <future>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <thread>
#include <tuple>
#include <unordered_set>

namespace visor::device {
namespace {

constexpr unsigned kVendorId = 0x2ca3;
constexpr unsigned kProductId = 0x0020;
// libusb-win32 reported a read timeout as -116; libusb-1.0 uses LIBUSB_ERROR_TIMEOUT.
constexpr int kReadTimeout = LIBUSB_ERROR_TIMEOUT;
constexpr std::uint8_t kFileTransferDestination = 0x5d;
constexpr std::uint8_t kCoreEvidenceDestination = 0x97;
constexpr char kCoreEvidencePath[] = "/data/export/exported/visor_evidence.json";
constexpr std::uint8_t kFileTransferCommand = 0x2a;
constexpr auto kUploadTimeout = std::chrono::minutes(10);
// Same descriptor bounds libusb-0.1 enforced on Windows.
constexpr int kMaxConfigurations = 8;
constexpr int kMaxInterfaces = 32;
constexpr int kMaxAlternateSettings = 128;

// ---- libusb-0.1 style shims over libusb-1.0 -------------------------------------------------

using usb_dev_handle = libusb_device_handle;

libusb_context* usb_context() {
    static libusb_context* context = [] {
        libusb_context* value = nullptr;
        return libusb_init(&value) == 0 ? value : nullptr;
    }();
    return context;
}

// Returns bytes moved, kReadTimeout when nothing moved before the deadline, or a negative error.
// A transfer that times out after moving some bytes reports those bytes, as libusb-win32 did.
int usb_bulk_transfer(usb_dev_handle* handle, int endpoint, char* bytes, int size, int timeout_ms) {
    if (!handle || size < 0) return LIBUSB_ERROR_INVALID_PARAM;
    int transferred = 0;
    // libusb-1.0 treats 0 as "wait forever"; every caller here means a bounded wait.
    const auto timeout = static_cast<unsigned>((std::max)(timeout_ms, 1));
    const int status = libusb_bulk_transfer(handle, static_cast<unsigned char>(endpoint),
        reinterpret_cast<unsigned char*>(bytes), size, &transferred, timeout);
    if (status == 0) return transferred;
    if (status == LIBUSB_ERROR_TIMEOUT) return transferred > 0 ? transferred : kReadTimeout;
    return status < 0 ? status : LIBUSB_ERROR_OTHER;
}

int usb_bulk_write(usb_dev_handle* handle, int endpoint, char* bytes, int size, int timeout_ms) {
    return usb_bulk_transfer(handle, endpoint & 0x7f, bytes, size, timeout_ms);
}

int usb_bulk_read(usb_dev_handle* handle, int endpoint, char* bytes, int size, int timeout_ms) {
    return usb_bulk_transfer(handle, endpoint | 0x80, bytes, size, timeout_ms);
}

int usb_control_msg(usb_dev_handle* handle, int request_type, int request, int value, int index,
                    char* bytes, int size, int timeout_ms) {
    return libusb_control_transfer(handle, static_cast<std::uint8_t>(request_type),
        static_cast<std::uint8_t>(request), static_cast<std::uint16_t>(value),
        static_cast<std::uint16_t>(index), reinterpret_cast<unsigned char*>(bytes),
        static_cast<std::uint16_t>(size), static_cast<unsigned>((std::max)(timeout_ms, 1)));
}

int usb_get_string_simple(usb_dev_handle* handle, int index, char* bytes, int size) {
    return libusb_get_string_descriptor_ascii(handle, static_cast<std::uint8_t>(index),
        reinterpret_cast<unsigned char*>(bytes), size);
}

int usb_claim_interface(usb_dev_handle* handle, int number) {
    return libusb_claim_interface(handle, number);
}

int usb_release_interface(usb_dev_handle* handle, int number) {
    return libusb_release_interface(handle, number);
}

void usb_close(usb_dev_handle* handle) {
    if (handle) libusb_close(handle);
}

usb_dev_handle* usb_open(libusb_device* device) {
    usb_dev_handle* handle = nullptr;
    return libusb_open(device, &handle) == 0 ? handle : nullptr;
}

// libusb-1.0 enumerates fresh on every libusb_get_device_list; only the context must exist.
bool refresh_usb_devices() { return usb_context() != nullptr; }

constexpr int USB_REQ_GET_CONFIGURATION = LIBUSB_REQUEST_GET_CONFIGURATION;
constexpr int USB_REQ_GET_INTERFACE = LIBUSB_REQUEST_GET_INTERFACE;

// ---- Platform layer -------------------------------------------------------------------------

// Passive process state. Accessing this never creates a USB worker or handle.
SharedUsbTargetState& target_state() { return shared_usb_target_state(); }

bool valid_upload_name(const std::string& name) {
    static constexpr char prefix[] = "visor-upload-";
    static constexpr char suffix[] = ".visorpart";
    if (name.size() <= sizeof(prefix) - 1 + sizeof(suffix) - 1 || name.size() > 180 ||
        name.compare(0, sizeof(prefix) - 1, prefix) != 0 ||
        name.compare(name.size() - (sizeof(suffix) - 1), sizeof(suffix) - 1, suffix) != 0)
        return false;
    return std::all_of(name.begin(), name.end(), [](unsigned char value) {
        return (value >= 'a' && value <= 'z') || (value >= 'A' && value <= 'Z') ||
            (value >= '0' && value <= '9') || value == '_' || value == '-' || value == '.' ||
            value == '[' || value == ']';
    });
}

bool md5_digest(const std::vector<std::uint8_t>& bytes,
                std::array<std::uint8_t, 16>& digest,
                std::string& error) {
    // The DJI receiver protocol requires MD5; it is a transfer checksum, not a security control.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5_CTX context;
    if (CC_MD5_Init(&context) != 1) {
        error = "macOS could not calculate the DJI transfer MD5.";
        return false;
    }
    std::size_t offset = 0;
    while (offset < bytes.size()) {
        const auto chunk = static_cast<CC_LONG>((std::min<std::size_t>)(bytes.size() - offset, 1u << 30));
        CC_MD5_Update(&context, bytes.data() + offset, chunk);
        offset += chunk;
    }
    CC_MD5_Final(digest.data(), &context);
#pragma clang diagnostic pop
    return true;
}

std::uint16_t next_duml_sequence() {
    static std::atomic<std::uint32_t> sequence{
        static_cast<std::uint32_t>(
            std::chrono::steady_clock::now().time_since_epoch().count())};
    return static_cast<std::uint16_t>(sequence.fetch_add(1, std::memory_order_relaxed) + 1);
}

// Calls visit(configuration, interface_descriptor) for every alternate setting, within the
// libusb-0.1 bounds. Returns false when a configuration cannot be read or a bound is exceeded.
template <typename Visit>
bool for_each_alternate(libusb_device* device, Visit&& visit) {
    libusb_device_descriptor descriptor{};
    if (!device || libusb_get_device_descriptor(device, &descriptor) != 0 ||
        descriptor.bNumConfigurations > kMaxConfigurations)
        return false;
    for (int index = 0; index < descriptor.bNumConfigurations; ++index) {
        libusb_config_descriptor* configuration = nullptr;
        if (libusb_get_config_descriptor(device, static_cast<std::uint8_t>(index), &configuration) != 0 ||
            !configuration)
            return false;
        bool ok = configuration->bNumInterfaces <= kMaxInterfaces;
        for (int number = 0; ok && number < configuration->bNumInterfaces; ++number) {
            const auto& interface = configuration->interface[number];
            if (interface.num_altsetting < 0 || interface.num_altsetting > kMaxAlternateSettings) {
                ok = false;
                break;
            }
            for (int alternate = 0; alternate < interface.num_altsetting; ++alternate)
                if (!visit(*configuration, interface.altsetting[alternate])) { ok = false; break; }
        }
        libusb_free_config_descriptor(configuration);
        if (!ok) return false;
    }
    return true;
}

bool has_duss_function_descriptor(libusb_device* device) {
    bool found = false;
    for_each_alternate(device, [&](const libusb_config_descriptor&, const libusb_interface_descriptor& value) {
        if (value.bInterfaceClass == 0xff && value.bInterfaceSubClass == 0x43 &&
            value.bInterfaceProtocol == 1 && value.bAlternateSetting == 0)
            found = true;
        return true;
    });
    return found;
}

ManagedUsbDescriptor read_managed_usb_descriptor(
    usb_dev_handle* handle, libusb_device* device, int required_interface = -1) {
    const auto reject = [](const char* message) {
        ManagedUsbDescriptor result;
        result.error = message;
        return result;
    };
    libusb_device_descriptor device_descriptor{};
    if (!handle || !device || libusb_get_device_descriptor(device, &device_descriptor) != 0 ||
        device_descriptor.bNumConfigurations == 0 ||
        device_descriptor.bNumConfigurations > kMaxConfigurations)
        return reject("USB configuration descriptors are unavailable or out of bounds.");
    unsigned char active = 0;
    if (usb_control_msg(handle, 0x80, USB_REQ_GET_CONFIGURATION, 0, 0,
            reinterpret_cast<char*>(&active), 1, 1000) != 1 || !active)
        return reject("Active USB configuration could not be read.");
    std::vector<UsbInterfaceDescriptorView> interfaces;
    const char* error = nullptr;
    const bool walked = for_each_alternate(device,
        [&](const libusb_config_descriptor& configuration, const libusb_interface_descriptor& descriptor) {
            if (configuration.bConfigurationValue != active) return true;
            // Do not read strings or attempt claims on ADB, ACM, RNDIS,
            // storage, or an arbitrary vendor function.
            if (descriptor.bInterfaceClass != 0xff ||
                descriptor.bInterfaceSubClass != 0x43 ||
                descriptor.bInterfaceProtocol != 1 ||
                descriptor.bAlternateSetting != 0) return true;
            if (descriptor.bNumEndpoints != 2 || !descriptor.endpoint || !descriptor.iInterface) {
                error = "DUSS function descriptor is incomplete.";
                return false;
            }
            std::array<char, 128> name{};
            const int count = usb_get_string_simple(handle, descriptor.iInterface,
                name.data(), static_cast<int>(name.size()));
            if (count <= 0 || count >= static_cast<int>(name.size())) {
                error = "DUSS function identity string could not be read.";
                return false;
            }
            UsbInterfaceDescriptorView view{active, descriptor.bInterfaceNumber,
                descriptor.bAlternateSetting, descriptor.bInterfaceClass,
                descriptor.bInterfaceSubClass, descriptor.bInterfaceProtocol,
                std::string(name.data(), static_cast<std::size_t>(count)), {}};
            for (int endpoint = 0; endpoint < descriptor.bNumEndpoints; ++endpoint) {
                const auto& ep = descriptor.endpoint[endpoint];
                view.endpoints.push_back({ep.bEndpointAddress, ep.bmAttributes, ep.wMaxPacketSize});
            }
            if (interfaces.size() == 256) {
                error = "DUSS function count exceeds supported bounds.";
                return false;
            }
            interfaces.push_back(std::move(view));
            return true;
        });
    if (error) return reject(error);
    if (!walked) return reject("USB interface descriptors exceed supported bounds.");
    return select_managed_usb_descriptor(device_descriptor.idVendor,
        device_descriptor.idProduct, active, interfaces, required_interface);
}

std::mutex& enumeration_mutex() {
    static std::mutex mutex;
    return mutex;
}

struct PhysicalUsbParent {
    unsigned count = 0;
    std::string instance;
    std::string serial;
    unsigned bus = 0;
    unsigned address = 0;
    std::string error;
};

PhysicalUsbParent physical_usb_parent() {
    PhysicalUsbParent result;
    const auto listed = mac_usb_parents(kVendorId, kProductId);
    if (!listed.error.empty()) {
        result.error = listed.error;
        return result;
    }
    std::set<std::string> parents;
    for (const auto& parent : listed.parents) {
        if (!parents.insert(parent.instance).second) continue;
        result.instance = parent.instance;
        result.serial = parent.serial;
        result.bus = parent.bus;
        result.address = parent.address;
    }
    result.count = static_cast<unsigned>(parents.size());
    if (result.error.empty() && result.count > 1)
        result.error = "Multiple physical DJI devices are ambiguous; disconnect the other device.";
    if (result.error.empty() && result.count == 1 && !UsbTargetIdentity::valid(result.serial))
        result.error = "macOS USB parent serial is missing or invalid.";
    return result;
}

bool same_physical_device(libusb_device* device, const PhysicalUsbParent& parent) {
    return device && libusb_get_bus_number(device) == parent.bus &&
        libusb_get_device_address(device) == parent.address;
}

std::string handle_serial(usb_dev_handle* handle, libusb_device* device) {
    std::array<char, 129> serial{};
    libusb_device_descriptor descriptor{};
    const int length = device && libusb_get_device_descriptor(device, &descriptor) == 0 &&
        descriptor.iSerialNumber ?
        usb_get_string_simple(handle, descriptor.iSerialNumber,
            serial.data(), static_cast<int>(serial.size())) : -1;
    return length > 0 && length < static_cast<int>(serial.size()) ?
        std::string(serial.data(), static_cast<std::size_t>(length)) : std::string{};
}

struct DussRoleDiscovery {
    usb_dev_handle* handle = nullptr;
    ManagedUsbDescriptor descriptor;
    std::string error;
    libusb_device* candidate = nullptr;
};

bool claimed_target_matches(usb_dev_handle* handle, libusb_device* candidate,
                            const ManagedUsbDescriptor& descriptor,
                            const PhysicalUsbParent& parent, const std::string& expected) {
    unsigned char active = 0, alternate = 0xff;
    const auto read = usb_control_msg(handle, 0x81, USB_REQ_GET_INTERFACE,
        0, descriptor.interface_number, reinterpret_cast<char*>(&alternate), 1, 300);
    const auto configured = usb_control_msg(handle, 0x80, USB_REQ_GET_CONFIGURATION,
        0, 0, reinterpret_cast<char*>(&active), 1, 300);
    const auto current = physical_usb_parent();
    return read == 1 && alternate == descriptor.alternate && configured == 1 &&
        active == descriptor.configuration && current.error.empty() &&
        current.instance == parent.instance && same_physical_device(candidate, current) &&
        usb_alias_matches_parent(current.count, current.serial,
            handle_serial(handle, candidate), expected);
}

// Frees a libusb device list on every return path.
struct DeviceList {
    libusb_device** devices = nullptr;
    ssize_t count = 0;
    DeviceList() {
        if (auto* context = usb_context()) count = libusb_get_device_list(context, &devices);
        if (count < 0) { count = 0; devices = nullptr; }
    }
    ~DeviceList() { if (devices) libusb_free_device_list(devices, 1); }
    bool ok() const { return devices != nullptr; }
};

// Query only descriptor-proven stock Bulk functions, once each. This mandatory
// Common/Version Inquiry is read-only protocol identity, not authorization.
// Keep a unique matched channel only for this handle's connection lifetime.
DussRoleDiscovery discover_duss_role(const PhysicalUsbParent& parent,
                                    const std::string& expected) {
    DussRoleDiscovery selected;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(4);
    std::set<std::tuple<int, int, int, int, int>> functions;
    unsigned matches = 0;
    const auto reject = [&](const std::string& error) {
        if (selected.handle) {
            usb_release_interface(selected.handle, selected.descriptor.interface_number);
            usb_close(selected.handle);
        }
        return DussRoleDiscovery{nullptr, {}, error};
    };
    DeviceList list;
    if (!list.ok()) return reject("USB enumeration failed.");
    for (ssize_t index = 0; index < list.count; ++index) {
        auto* candidate = list.devices[index];
        libusb_device_descriptor device_descriptor{};
        if (libusb_get_device_descriptor(candidate, &device_descriptor) != 0 ||
            device_descriptor.idVendor != kVendorId ||
            device_descriptor.idProduct != kProductId ||
            !has_duss_function_descriptor(candidate)) continue;
        if (std::chrono::steady_clock::now() >= deadline)
            return reject("DUSS command-role discovery exceeded its bounded deadline.");
        if (!same_physical_device(candidate, parent))
            return reject("libusb device does not match the macOS registry parent; command role is unresolved.");
        // On Windows every composite interface is its own libusb-win32 alias device, so each alias
        // shows one DUSS function. On macOS the Goggles 3 are one device with several identical
        // "BULK Interface" functions (3, 4, 5 and 6 were observed), so each is examined on its own
        // here, exactly as one alias would be: own descriptor check, claim, identity inquiry.
        auto* handle = usb_open(candidate);
        if (!handle) return reject("The DJI USB device could not be opened; close other goggles software.");
        // Ends a failed probe: releases this probe's claim and closes the handle unless the
        // already selected function lives on it (reject() then releases and closes it once).
        const auto abandon = [&](int claimed, const std::string& error) {
            if (claimed >= 0 && !(selected.handle == handle && claimed == selected.descriptor.interface_number))
                usb_release_interface(handle, claimed);
            if (selected.handle != handle) usb_close(handle);
            return reject(error);
        };
        const auto serial = handle_serial(handle, candidate);
        if (!usb_alias_matches_parent(parent.count, parent.serial, serial, expected))
            return abandon(-1, "USB device serial does not match the physical parent and pinned target.");
        std::set<int> numbers;
        for_each_alternate(candidate, [&](const libusb_config_descriptor&, const libusb_interface_descriptor& value) {
            if (value.bInterfaceClass == 0xff && value.bInterfaceSubClass == 0x43 &&
                value.bInterfaceProtocol == 1 && value.bAlternateSetting == 0)
                numbers.insert(value.bInterfaceNumber);
            return true;
        });
        for (const int number : numbers) {
            if (std::chrono::steady_clock::now() >= deadline)
                return abandon(-1, "DUSS command-role discovery exceeded its bounded deadline.");
            const auto descriptor = read_managed_usb_descriptor(handle, candidate, number);
            if (!descriptor.valid) return abandon(-1, descriptor.error);
            const auto function = std::make_tuple(descriptor.configuration, descriptor.interface_number,
                descriptor.alternate, descriptor.endpoint_in, descriptor.endpoint_out);
            if (!functions.insert(function).second) continue;
            if (usb_claim_interface(handle, descriptor.interface_number) != 0)
                return abandon(-1, "A DUSS function could not be claimed; close other goggles software.");
            if (!claimed_target_matches(handle, candidate, descriptor, parent, expected))
                return abandon(descriptor.interface_number,
                    "Physical USB identity, configuration or alternate changed during role discovery.");
            const DumlCommand inquiry{0x0a, 0x3c, next_duml_sequence(), 0, 1, {}};
            const auto bytes = encode_duml_command(inquiry);
            const auto write_timeout = duml_remaining_timeout_ms(deadline,
                std::chrono::steady_clock::now(), 200);
            bool valid = false;
            if (write_timeout && usb_bulk_write(handle, descriptor.endpoint_out,
                    reinterpret_cast<char*>(const_cast<std::uint8_t*>(bytes.data())),
                    static_cast<int>(bytes.size()), write_timeout) == static_cast<int>(bytes.size())) {
                DumlResponseStream response(inquiry);
                const auto reply_deadline = (std::min)(deadline,
                    std::chrono::steady_clock::now() + std::chrono::milliseconds(400));
                for (;;) {
                    const int timeout = duml_remaining_timeout_ms(reply_deadline,
                        std::chrono::steady_clock::now(), 100);
                    if (!timeout) break;
                    std::array<char, 4096> input{};
                    const int count = usb_bulk_read(handle, descriptor.endpoint_in,
                        input.data(), static_cast<int>(input.size()), timeout);
                    if (std::chrono::steady_clock::now() >= reply_deadline) break;
                    if (count == kReadTimeout || count == 0) continue;
                    if (count < 0) break;
                    const auto reply = response.feed(reinterpret_cast<const std::uint8_t*>(input.data()),
                        static_cast<std::size_t>(count));
                    if (response.failed()) break;
                    if (reply) { valid = stock_version_reply(*reply); break; }
                }
            }
            if (valid && !claimed_target_matches(handle, candidate, descriptor, parent, expected))
                return abandon(descriptor.interface_number,
                    "Physical USB target changed after command-role identity inquiry.");
            if (valid && ++matches == 1) {
                selected.handle = handle;
                selected.descriptor = descriptor;
                selected.candidate = candidate;
                continue;
            }
            usb_release_interface(handle, descriptor.interface_number);
            if (valid)
                return abandon(-1, "Multiple DUSS functions answered the stock identity inquiry; command role is ambiguous.");
        }
        if (selected.handle != handle) usb_close(handle);
    }
    if (std::chrono::steady_clock::now() >= deadline)
        return reject("DUSS command-role discovery exceeded its bounded deadline.");
    const auto current = physical_usb_parent();
    if (!current.error.empty() || current.instance != parent.instance || current.count != 1)
        return reject("Physical USB parent changed during command-role discovery.");
    if (!selected.handle) return reject("No DUSS function returned a valid matched ZV902 stock identity.");
    if (!claimed_target_matches(selected.handle, selected.candidate, selected.descriptor, parent, expected))
        return reject("Selected command-role handle identity changed before admission.");
    if (std::chrono::steady_clock::now() >= deadline)
        return reject("DUSS command-role discovery exceeded its bounded deadline.");
    // The open handle keeps its own reference to the device; the list reference ends here.
    selected.candidate = nullptr;
    return selected;
}

std::string usb_error(const char* prefix, int code) {
    const char* detail = libusb_error_name(code);
    return std::string(prefix) + ": " + (detail ? detail : "unknown libusb error") +
        " (" + std::to_string(code) + ")";
}

