//! Bose device catalog — known BMAP-capable devices.
//!
//! Sourced from Bose's BoseProductId registry. The registry's `value`
//! field is the product ID reported over Bluetooth Modalias; verified
//! against WOLVERINE (0x4082) and EDITH (0x4062).

/// All Bose USB devices share this vendor ID.
pub const BOSE_USB_VID: u16 = 0x05A7;

/// BMAP Bluetooth service UUID (SDP record).
pub const BMAP_UUID: &str = "00000000-deca-fade-deca-deafdecacaff";

/// Device category.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Category {
    Headphones,
    Earbuds,
    Speaker,
}

/// A known Bose BMAP device.
#[derive(Debug, Clone)]
pub struct BoseDevice {
    pub product_id: u16,
    pub codename: &'static str,
    pub name: &'static str,
    pub category: Category,
    /// Library config key, or None if not yet supported.
    pub config: Option<&'static str>,
}

/// All known BMAP-capable Bose devices.
pub const CATALOG: &[BoseDevice] = include!("catalog_data.rs");

/// Look up a Bose device by product ID.
pub fn lookup_device(product_id: u16) -> Option<&'static BoseDevice> {
    CATALOG.iter().find(|d| d.product_id == product_id)
}

/// All devices with active library support.
pub fn supported_devices() -> Vec<&'static BoseDevice> {
    CATALOG.iter().filter(|d| d.config.is_some()).collect()
}

/// Check if a product ID has an active library implementation.
pub fn is_supported(product_id: u16) -> bool {
    lookup_device(product_id).map_or(false, |d| d.config.is_some())
}

/// Get USB vendor/product ID pair for a known device.
pub fn usb_ids(product_id: u16) -> Option<(u16, u16)> {
    if lookup_device(product_id).is_some() {
        Some((BOSE_USB_VID, product_id))
    } else {
        None
    }
}

/// Generate a Bluetooth Modalias string for a known device.
pub fn modalias(product_id: u16) -> Option<String> {
    if lookup_device(product_id).is_some() {
        Some(format!("bluetooth:v{:04X}p{:04X}d0000", BOSE_USB_VID, product_id))
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_lookup_known() {
        let dev = lookup_device(0x4082).unwrap();
        assert_eq!(dev.codename, "wolverine");
        assert_eq!(dev.name, "QuietComfort Ultra Headphones (2nd Gen)");
        assert_eq!(dev.config, Some("qc_ultra2"));
    }

    #[test]
    fn test_lookup_qc35_original() {
        let dev = lookup_device(0x400C).unwrap();
        assert_eq!(dev.codename, "wolfcastle");
        assert_eq!(dev.config, Some("qc35"));
    }

    #[test]
    fn test_lookup_qc_ultra2_earbuds() {
        let dev = lookup_device(0x4062).unwrap();
        assert_eq!(dev.codename, "edith");
        assert_eq!(dev.config, Some("qc_ultra2_earbuds"));
    }

    #[test]
    fn test_lookup_qc_headphones_gen2() {
        let dev = lookup_device(0x4083).unwrap();
        assert_eq!(dev.name, "QuietComfort Headphones (2nd Gen)");
        assert_eq!(dev.config, Some("qc_ultra2"));
    }

    #[test]
    fn test_lookup_qc_prince() {
        let dev = lookup_device(0x4075).unwrap();
        assert_eq!(dev.codename, "prince");
        assert_eq!(dev.config, Some("qc_prince"));
    }

    #[test]
    fn test_lookup_unknown() {
        assert!(lookup_device(0xFFFF).is_none());
    }

    #[test]
    fn test_is_supported() {
        assert!(is_supported(0x4082)); // wolverine
        assert!(is_supported(0x4062)); // edith
        assert!(is_supported(0x4083)); // QC Headphones (2nd Gen)
        assert!(is_supported(0x4075)); // prince
        assert!(is_supported(0x402F)); // lando
        assert!(is_supported(0x4039)); // duran
        assert!(is_supported(0x4024)); // goodyear (NC 700)
        assert!(is_supported(0x4068)); // serena
        assert!(is_supported(0x4020)); // baywolf
        assert!(is_supported(0x400C)); // wolfcastle
        assert!(!is_supported(0x4066)); // lonestarr, no config
        assert!(!is_supported(0xFFFF));
    }

    #[test]
    fn test_supported_devices() {
        let devs = supported_devices();
        assert!(devs.len() >= 4); // wolfcastle, baywolf, edith, wolverine
        assert!(devs.iter().all(|d| d.config.is_some()));
    }

    #[test]
    fn test_usb_ids() {
        let (vid, pid) = usb_ids(0x4082).unwrap();
        assert_eq!(vid, 0x05A7);
        assert_eq!(pid, 0x4082);
        assert!(usb_ids(0xFFFF).is_none());
    }

    #[test]
    fn test_modalias() {
        let m = modalias(0x4082).unwrap();
        assert_eq!(m, "bluetooth:v05A7p4082d0000");
        assert!(modalias(0xFFFF).is_none());
    }
}
