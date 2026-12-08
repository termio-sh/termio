//! What kind of machine this daemon runs on, sent in `hello_ok.machine` so a
//! client can draw a MacBook as a MacBook and a VPS as a cloud. The host
//! describes itself; the client decides how to draw it.
//!
//! The answer is one word from a closed set. A client that meets a word it
//! does not know draws its generic host icon, so a new kind never breaks an
//! old app.

use std::sync::OnceLock;

/// This machine's kind, read once and kept for the daemon's lifetime.
pub fn kind() -> &'static str {
    static KIND: OnceLock<&'static str> = OnceLock::new();
    KIND.get_or_init(detect)
}

#[cfg(target_os = "macos")]
fn detect() -> &'static str {
    // `product-name` ("MacBook Pro (14-inch, M5)") is the only reliable name on
    // Apple silicon: `hw.model` there is `Mac17,2` for a laptop and a desktop
    // alike. Intel Macs carry no `product-name`, but their `hw.model` still
    // says what they are (`MacBookPro16,1`, `Macmini8,1`).
    let product = std::process::Command::new("/usr/sbin/ioreg")
        .args(["-r", "-d1", "-k", "product-name"])
        .output()
        .ok()
        .and_then(|output| product_name(&String::from_utf8_lossy(&output.stdout)));
    let model = std::process::Command::new("/usr/sbin/sysctl")
        .args(["-n", "hw.model"])
        .output()
        .ok()
        .map(|output| String::from_utf8_lossy(&output.stdout).trim().to_string());
    mac_kind(product.as_deref(), model.as_deref())
}

#[cfg(target_os = "linux")]
fn detect() -> &'static str {
    let read = |name: &str| std::fs::read_to_string(format!("/sys/class/dmi/id/{name}")).ok();
    linux_kind(read("sys_vendor").as_deref(), read("chassis_type").as_deref())
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn detect() -> &'static str {
    "server"
}

/// The value of `"product-name" = <"…">` in `ioreg` output.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn product_name(ioreg: &str) -> Option<String> {
    let line = ioreg.lines().find(|line| line.contains("\"product-name\""))?;
    let start = line.find("<\"")? + 2;
    let end = line[start..].find("\">")? + start;
    Some(line[start..end].trim_end_matches('\0').to_string())
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn mac_kind(product: Option<&str>, model: Option<&str>) -> &'static str {
    let name = product.or(model).unwrap_or_default().to_ascii_lowercase();
    let name = name.replace(' ', "");
    if name.starts_with("macbook") {
        "macbook"
    } else if name.starts_with("macmini") {
        "macmini"
    } else if name.starts_with("macstudio") {
        "macstudio"
    } else if name.starts_with("imac") {
        "imac"
    } else if name.starts_with("macpro") {
        "macpro"
    } else {
        "mac"
    }
}

/// Vendors whose DMI `sys_vendor` means a rented VM. Matched as a lowercase
/// prefix of the vendor string.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
const CLOUD_VENDORS: &[&str] = &[
    "amazon ec2",
    "google",
    "digitalocean",
    "hetzner",
    "linode",
    "akamai",
    "vultr",
    "oracle",
    "alibaba",
    "tencent",
    "scaleway",
    "ovh",
    "upcloud",
];

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn linux_kind(vendor: Option<&str>, chassis: Option<&str>) -> &'static str {
    let vendor = vendor.unwrap_or_default().trim().to_ascii_lowercase();
    if CLOUD_VENDORS.iter().any(|cloud| vendor.starts_with(cloud)) {
        return "cloud";
    }
    // SMBIOS chassis types that are carried: portable, laptop, notebook,
    // sub-notebook, convertible, detachable.
    match chassis.unwrap_or_default().trim() {
        "8" | "9" | "10" | "14" | "31" | "32" => "laptop",
        _ => "server",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_product_name_out_of_ioreg() {
        let output = "+-o J614sAP  <class IOPlatformExpertDevice>\n    {\n      \"product-name\" = <\"MacBook Pro (14-inch, M5)\">\n    }\n";
        assert_eq!(product_name(output).as_deref(), Some("MacBook Pro (14-inch, M5)"));
        assert_eq!(product_name("no such key"), None);
    }

    #[test]
    fn names_a_mac_by_its_product_name_before_its_model() {
        assert_eq!(mac_kind(Some("MacBook Pro (14-inch, M5)"), Some("Mac17,2")), "macbook");
        assert_eq!(mac_kind(Some("Mac mini (2024)"), Some("Mac16,10")), "macmini");
        assert_eq!(mac_kind(Some("Mac Studio (2025)"), Some("Mac16,9")), "macstudio");
        assert_eq!(mac_kind(None, Some("MacBookAir10,1")), "macbook");
        assert_eq!(mac_kind(None, Some("Macmini8,1")), "macmini");
        assert_eq!(mac_kind(None, Some("iMac20,1")), "imac");
        assert_eq!(mac_kind(None, Some("Mac17,2")), "mac");
        assert_eq!(mac_kind(None, None), "mac");
    }

    #[test]
    fn names_a_linux_box_cloud_laptop_or_server() {
        assert_eq!(linux_kind(Some("Hetzner\n"), Some("1\n")), "cloud");
        assert_eq!(linux_kind(Some("Amazon EC2"), None), "cloud");
        assert_eq!(linux_kind(Some("LENOVO"), Some("10\n")), "laptop");
        assert_eq!(linux_kind(Some("QEMU"), Some("1")), "server");
        assert_eq!(linux_kind(None, None), "server");
    }
}
