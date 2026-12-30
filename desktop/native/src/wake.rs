//! Validate physical addresses before a Wake-on-LAN packet is built.
pub fn parse_mac(text: &str) -> Option<[u8; 6]> {
    let text = text.trim();
    let hex = if text.len() == 17 {
        let separator = text.as_bytes()[2];
        if !matches!(separator, b':' | b'-') {
            return None;
        }
        let parts: Vec<_> = text.split(char::from(separator)).collect();
        if parts.len() != 6 || parts.iter().any(|part| part.len() != 2) {
            return None;
        }
        parts.concat()
    } else {
        text.to_owned()
    };
    if hex.len() != 12 || !hex.as_bytes().iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    let mut mac = [0; 6];
    for (index, byte) in mac.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&hex[index * 2..index * 2 + 2], 16).ok()?;
    }
    (mac != [0; 6] && mac[0] & 1 == 0).then_some(mac)
}

pub fn magic_packet(mac: [u8; 6]) -> [u8; 102] {
    let mut packet = [0xff; 102];
    packet[6..].as_chunks_mut::<6>().0.fill(mac);
    packet
}
