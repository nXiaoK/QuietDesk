fn main() {
    #[cfg(feature = "desktop")]
    {
        println!("cargo:rerun-if-changed=src/native");
        let mut build = cc::Build::new();
        let packages = [
            "libpipewire-0.3",
            "sdl2",
            "libavcodec",
            "libavutil",
            "libswscale",
            "gtk+-3.0",
            "ayatana-appindicator3-0.1",
            "xcb-xtest",
            "xcb",
            "libsystemd",
            "gio-unix-2.0",
            "gstreamer-app-1.0",
            "gstreamer-video-1.0",
        ];
        let probe = |package, cargo_metadata| {
            let mut config = pkg_config::Config::new();
            config.cargo_metadata(cargo_metadata);
            if package == "sdl2" {
                config.atleast_version("2.26");
            }
            config
                .probe(package)
                .unwrap_or_else(|error| panic!("Desktop dependency {package}: {error}"))
        };
        for package in packages {
            build.includes(probe(package, false).include_paths);
        }
        build
            .files([
                "src/native/session_microphone.c",
                "src/native/window.c",
                "src/native/tray.c",
                "src/native/session_toolbar.c",
                "src/native/decoder.c",
                "src/native/x11_host.c",
                "src/native/portal_host.c",
            ])
            .compile("quietdesk_desktop");

        // GNU ld with --as-needed resolves the static adapter before its shared libraries.
        for package in packages {
            probe(package, true);
        }
    }
}
