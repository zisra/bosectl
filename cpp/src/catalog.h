// Bose device catalog — known BMAP-capable devices.
// Sourced from Bose's BoseProductId registry. The registry's `value`
// field is the product ID reported over Bluetooth Modalias; verified
// against WOLVERINE (0x4082) and EDITH (0x4062).
#pragma once

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace bmap {

/// All Bose USB devices share this vendor ID.
constexpr uint16_t BOSE_USB_VID = 0x05A7;

/// BMAP Bluetooth service UUID (SDP record).
constexpr const char* BMAP_UUID = "00000000-deca-fade-deca-deafdecacaff";

enum class Category { Headphones, Earbuds, Speaker };

struct BoseDevice {
    uint16_t product_id;
    const char* codename;
    const char* name;
    Category category;
    const char* config;  // nullptr if not yet supported
};

/// All known BMAP-capable Bose devices.
inline const std::vector<BoseDevice>& catalog() {
    static const std::vector<BoseDevice> devices = {
#include "catalog_data.inc"
    };
    return devices;
}

/// Look up a Bose device by product ID.
inline const BoseDevice* lookup_device(uint16_t product_id) {
    for (auto& d : catalog()) {
        if (d.product_id == product_id) return &d;
    }
    return nullptr;
}

/// All devices with active library support.
inline std::vector<const BoseDevice*> supported_devices() {
    std::vector<const BoseDevice*> result;
    for (auto& d : catalog()) {
        if (d.config) result.push_back(&d);
    }
    return result;
}

/// Check if a product ID has an active library implementation.
inline bool is_supported(uint16_t product_id) {
    auto* d = lookup_device(product_id);
    return d && d->config;
}

/// Get USB vendor/product ID pair for a known device.
inline std::optional<std::pair<uint16_t, uint16_t>> usb_ids(uint16_t product_id) {
    if (lookup_device(product_id))
        return std::make_pair(BOSE_USB_VID, product_id);
    return std::nullopt;
}

/// Generate a Bluetooth Modalias string for a known device.
inline std::optional<std::string> modalias(uint16_t product_id) {
    if (lookup_device(product_id)) {
        char buf[40];
        snprintf(buf, sizeof(buf), "bluetooth:v%04Xp%04Xd0000", BOSE_USB_VID, product_id);
        return std::string(buf);
    }
    return std::nullopt;
}

} // namespace bmap
