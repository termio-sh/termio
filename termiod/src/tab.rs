//! A tab's printed id and link. A Termio tab (an app sidebar row) is keyed by
//! a UUID, which is also the daemon session name of a tab the app created.
//! People and agents see it as a TypeID (github.com/jetify-com/typeid):
//! `tab_` plus the 16 bytes in lowercase Crockford base32, 26 characters,
//! 128 bits left-padded to 130 so the first character is 0-7. The link is the
//! opaque URI `<scheme>:tab_…`, where the scheme is the channel's.

const PREFIX: &str = "tab_";
const ALPHABET: &[u8; 32] = b"0123456789abcdefghjkmnpqrstvwxyz";
const ENCODED_LENGTH: usize = 26;

/// The fewest characters after `tab_` that address a tab by prefix, the same
/// floor the hex prefixes had: shorter ones collide too often to be useful.
pub const MINIMUM_PREFIX: usize = 8;

/// `tab_` + the TypeID suffix of `bytes`.
pub fn encode(bytes: [u8; 16]) -> String {
    let value = u128::from_be_bytes(bytes);
    let mut suffix = [0u8; ENCODED_LENGTH];
    for (index, slot) in suffix.iter_mut().enumerate() {
        let shift = 5 * (ENCODED_LENGTH - 1 - index);
        *slot = ALPHABET[((value >> shift) & 0x1f) as usize];
    }
    let mut id = String::with_capacity(PREFIX.len() + ENCODED_LENGTH);
    id.push_str(PREFIX);
    id.extend(suffix.iter().map(|byte| *byte as char));
    id
}

/// The 16 bytes a full `tab_…` id carries. Case-insensitive. `None` for a
/// missing prefix, a wrong length, a character outside the alphabet, or a
/// first character above `7`, which would overflow 128 bits.
pub fn decode(id: &str) -> Option<[u8; 16]> {
    let suffix = suffix_of(id)?;
    if suffix.len() != ENCODED_LENGTH || suffix.as_bytes()[0] > b'7' {
        return None;
    }
    let mut value: u128 = 0;
    for byte in suffix.bytes() {
        value = (value << 5) | u128::from(digit(byte)?);
    }
    Some(value.to_be_bytes())
}

/// The lowercase suffix after `tab_` when `token` is a tab id or a prefix of
/// one: `MINIMUM_PREFIX` to 26 alphabet characters. Case-insensitive.
pub fn prefix_of(token: &str) -> Option<String> {
    let suffix = suffix_of(token)?;
    let fits = (MINIMUM_PREFIX..=ENCODED_LENGTH).contains(&suffix.len())
        && suffix.bytes().all(|byte| digit(byte).is_some())
        && suffix.as_bytes()[0] <= b'7';
    fits.then_some(suffix)
}

/// The `tab_…` token inside `link` when it is this scheme's opaque link,
/// `<scheme>:tab_…`, with any `?…` query dropped. The scheme compares
/// case-insensitively, as URI schemes do. `None` for any other shape,
/// including another channel's scheme.
pub fn token_of_link<'a>(link: &'a str, scheme: &str) -> Option<&'a str> {
    let (link_scheme, rest) = link.split_once(':')?;
    if !link_scheme.eq_ignore_ascii_case(scheme) {
        return None;
    }
    let token = rest.split('?').next().unwrap_or("");
    suffix_of(token).map(|_| token)
}

/// Whether `token` looks like a tab link of any Termio channel: a `termio`
/// scheme, a colon, then `tab_`. Shape only, for telling an address from
/// prompt text; resolution decides whether it names anything.
pub fn is_link_shaped(token: &str) -> bool {
    let Some((scheme, rest)) = token.split_once(':') else {
        return false;
    };
    let scheme = scheme.to_ascii_lowercase();
    scheme.starts_with("termio")
        && scheme[6..].chars().all(|character| character.is_ascii_lowercase() || character == '-')
        && rest.to_ascii_lowercase().starts_with(PREFIX)
        && !rest.contains(char::is_whitespace)
}

/// `<scheme>:tab_…` for a tab id.
pub fn link(scheme: &str, id: &str) -> String {
    format!("{scheme}:{id}")
}

/// The tab id of an 8-4-4-4-12 UUID string, such as an app-created daemon
/// session's name. `None` for anything else.
pub fn id_of_uuid(uuid: &str) -> Option<String> {
    parse_uuid(uuid).map(encode)
}

/// The lowercase 8-4-4-4-12 UUID string a full tab id carries.
pub fn uuid_of_id(id: &str) -> Option<String> {
    decode(id).map(format_uuid)
}

fn suffix_of(token: &str) -> Option<String> {
    let (head, suffix) = token.split_at_checked(PREFIX.len())?;
    head.eq_ignore_ascii_case(PREFIX).then(|| suffix.to_ascii_lowercase())
}

fn digit(byte: u8) -> Option<u8> {
    ALPHABET
        .iter()
        .position(|candidate| *candidate == byte.to_ascii_lowercase())
        .map(|index| index as u8)
}

fn parse_uuid(text: &str) -> Option<[u8; 16]> {
    let shaped = text.len() == 36
        && text.char_indices().all(|(index, character)| match index {
            8 | 13 | 18 | 23 => character == '-',
            _ => character.is_ascii_hexdigit(),
        });
    if !shaped {
        return None;
    }
    let hex: String = text.chars().filter(|character| *character != '-').collect();
    u128::from_str_radix(&hex, 16).ok().map(u128::to_be_bytes)
}

fn format_uuid(bytes: [u8; 16]) -> String {
    let hex = format!("{:032x}", u128::from_be_bytes(bytes));
    format!("{}-{}-{}-{}-{}", &hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..])
}

#[cfg(test)]
mod tests {
    use super::*;

    const VECTORS: [(&str, &str); 4] = [
        ("00000000-0000-0000-0000-000000000000", "tab_00000000000000000000000000"),
        ("00000000-0000-0000-0000-000000000001", "tab_00000000000000000000000001"),
        ("0188bac7-4afa-78aa-bc3b-bd1eef28d881", "tab_01h2xcejqtf2nbrexx3vqjhp41"),
        ("ffffffff-ffff-ffff-ffff-ffffffffffff", "tab_7zzzzzzzzzzzzzzzzzzzzzzzzz"),
    ];

    #[test]
    fn the_spec_vectors_encode() {
        for (uuid, id) in VECTORS {
            assert_eq!(id_of_uuid(uuid).as_deref(), Some(id), "{uuid}");
            assert_eq!(id_of_uuid(&uuid.to_uppercase()).as_deref(), Some(id), "{uuid}");
        }
    }

    #[test]
    fn the_spec_vectors_decode() {
        for (uuid, id) in VECTORS {
            assert_eq!(uuid_of_id(id).as_deref(), Some(uuid), "{id}");
            assert_eq!(uuid_of_id(&id.to_uppercase()).as_deref(), Some(uuid), "{id}");
        }
    }

    #[test]
    fn decoding_rejects_malformed_ids() {
        // Wrong length, one short and one long.
        assert_eq!(decode("tab_0000000000000000000000000"), None);
        assert_eq!(decode("tab_000000000000000000000000000"), None);
        // Characters Crockford base32 leaves out.
        assert_eq!(decode("tab_0000000000000000000000000u"), None);
        assert_eq!(decode("tab_0000000000000000000000000i"), None);
        assert_eq!(decode("tab_0000000000000000000000000-"), None);
        // A first character above 7 overflows 128 bits.
        assert_eq!(decode("tab_80000000000000000000000000"), None);
        // Another prefix, or none.
        assert_eq!(decode("tag_00000000000000000000000000"), None);
        assert_eq!(decode("00000000000000000000000000"), None);
        assert_eq!(decode(""), None);
    }

    #[test]
    fn a_prefix_needs_eight_alphabet_characters() {
        assert_eq!(prefix_of("tab_01h2xcej").as_deref(), Some("01h2xcej"));
        assert_eq!(prefix_of("TAB_01H2XCEJ").as_deref(), Some("01h2xcej"));
        assert_eq!(prefix_of("tab_01h2xce"), None);
        assert_eq!(prefix_of("tab_01h2xcel"), None);
        assert_eq!(prefix_of("tab_91h2xcej"), None);
        assert_eq!(prefix_of("tab_01h2xcejqtf2nbrexx3vqjhp41x"), None);
        assert_eq!(prefix_of("01h2xcej"), None);
    }

    #[test]
    fn a_link_is_this_schemes_opaque_uri() {
        let id = "tab_01h2xcejqtf2nbrexx3vqjhp41";
        assert_eq!(token_of_link(&format!("termio:{id}"), "termio"), Some(id));
        assert_eq!(token_of_link(&format!("TERMIO:{id}"), "termio"), Some(id));
        assert_eq!(token_of_link(&format!("termio:{id}?host=box"), "termio"), Some(id));
        assert_eq!(token_of_link(&format!("termio-dev:{id}"), "termio-dev"), Some(id));
        assert_eq!(token_of_link(&format!("termio-dev:{id}"), "termio"), None);
        assert_eq!(token_of_link("termio://session/8de0b387", "termio"), None);
        assert_eq!(token_of_link(id, "termio"), None);
        assert_eq!(link("termio", id), format!("termio:{id}"));
    }

    #[test]
    fn link_shape_ignores_the_channel() {
        assert!(is_link_shaped("termio:tab_01h2xcej"));
        assert!(is_link_shaped("termio-dev:tab_x"));
        assert!(!is_link_shaped("termio://session/8de0b387"));
        assert!(!is_link_shaped("https:tab_x"));
        assert!(!is_link_shaped("termio:tab_ has space"));
        assert!(!is_link_shaped("fix the build"));
    }
}
