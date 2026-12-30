const MAX_FRAME_BYTES: usize = 2 * 1024 * 1024;
const MAX_CERT_BYTES: usize = 64 * 1024;
const MAX_CERTIFICATES: usize = 1024;

fn decode_anchors(mut frame: &[u8]) -> Option<Vec<Vec<u8>>> {
    if frame.is_empty() || frame.len() > MAX_FRAME_BYTES {
        return None;
    }
    let mut roots = Vec::new();
    while !frame.is_empty() {
        let (size, rest) = frame.split_at_checked(size_of::<u32>())?;
        let len = u32::from_be_bytes(size.try_into().ok()?) as usize;
        if len == 0 || len > MAX_CERT_BYTES || roots.len() >= MAX_CERTIFICATES {
            return None;
        }
        let (der, rest) = rest.split_at_checked(len)?;
        roots.push(der.to_vec());
        frame = rest;
    }
    Some(roots)
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub unsafe extern "system" fn Java_local_quietdesk_mobile_core_NativeBridge_installSystemRelayAnchors(
    env: *mut crate::jni_ffi::JNIEnv,
    _class: crate::jni_ffi::jclass,
    frame: crate::jni_ffi::jbyteArray,
) -> crate::jni_ffi::jboolean {
    let Some(bytes) = (unsafe { crate::jni_ffi::read_jbyte_array(env, frame, MAX_FRAME_BYTES) })
    else {
        return 0;
    };
    let Some(roots) = decode_anchors(&bytes) else {
        return 0;
    };
    quietdesk_core::relay::install_android_relay_system_anchors(&roots).is_ok() as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forwards_only_complete_bounded_certificate_frames() {
        let input = [0, 0, 0, 2, 0x30, 0x01, 0, 0, 0, 1, 0x30];
        assert_eq!(
            decode_anchors(&input),
            Some(vec![vec![0x30, 0x01], vec![0x30]])
        );
        assert!(decode_anchors(&input[..input.len() - 1]).is_none());
        assert!(decode_anchors(&[0, 0, 0, 0]).is_none());
        assert!(decode_anchors(&(MAX_CERT_BYTES as u32 + 1).to_be_bytes()).is_none());
    }
}
