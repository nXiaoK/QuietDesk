#[cfg(windows)]
fn main() -> Result<(), quietdesk_assist_sdk::LaunchError> {
    use quietdesk_assist_sdk::{AssistanceHost, State};
    use std::io;
    use std::path::PathBuf;

    let Some(application) = std::env::args_os().nth(1) else {
        eprintln!("Usage: assist-host.exe C:\\path\\to\\QuietDeskAssist.exe");
        std::process::exit(2);
    };
    println!("P opens the panel, S reads status, E ends assistance. Press Enter after each command.");
    let mut host = AssistanceHost::new(&PathBuf::from(application))?;
    for line in io::stdin().lines().map_while(Result::ok) {
        let state = match line.trim() {
            "P" | "p" => host.present(),
            "S" | "s" => host.status(),
            "E" | "e" => {
                println!("{:?}", host.end());
                break;
            }
            _ => continue,
        };
        println!("{state:?}");
        if state == State::Closed {
            break;
        }
    }
    Ok(())
}

#[cfg(not(windows))]
fn main() {
    eprintln!("Run this example on Windows.");
}
