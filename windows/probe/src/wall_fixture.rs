//! Loopback-only companion for the isolated Swift screen wall check.
use quietdesk_core::error::{DeskError, Result};
use quietdesk_core::{PairingKey, screen_wall::Viewer};
use std::collections::HashMap;
use std::time::Duration;
use tokio::net::TcpStream;
use uuid::Uuid;

pub async fn run(options: &HashMap<String, String>) -> Result<()> {
    let invalid = || DeskError::invalid("Missing screen wall fixture parameters");
    let port: u16 = options.get("port").ok_or_else(invalid)?.parse().map_err(|_| invalid())?;
    let id: Uuid = options.get("installation").ok_or_else(invalid)?.parse().map_err(|_| invalid())?;
    let key = PairingKey::from_bytes([0x47; 32]);
    let socket = TcpStream::connect(("127.0.0.1", port)).await?;
    let mut viewer = Viewer::open(socket, id, &key, None, true).await?;
    if viewer.width != 480 || viewer.height != 270 || viewer.name != "Synthetic Mac" || viewer.acknowledge().await.is_ok() {
        return Err(DeskError::invalid("Unexpected fixture hello or unbound acknowledgement"));
    }
    let frame = viewer.next_frame().await?;
    let start = tokio::time::Instant::now();
    if !frame.is_key_frame() || frame.annex_b()?.is_empty() || viewer.next_frame().await.is_ok() {
        return Err(DeskError::invalid("Invalid fixture frame or unbounded buffering"));
    }
    viewer.acknowledge().await?;
    if start.elapsed() < Duration::from_millis(450) || viewer.acknowledge().await.is_ok() {
        return Err(DeskError::invalid("Screen wall acknowledgement pacing failed"));
    }
    println!("PASS Rust viewer received Swift H.264 {}x{} over scoped screen-wall TLS", viewer.width, viewer.height);
    Ok(())
}
