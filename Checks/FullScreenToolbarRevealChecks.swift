import CoreGraphics
import QuietDeskCore

func runFullScreenToolbarRevealChecks() {
    typealias Reveal = FullScreenToolbarReveal

    run("The full-screen toolbar answers to the top-centre edge only, including the menu bar strip above it") {
        let width: CGFloat = 1728
        let centre = width / 2
        try check(Reveal.zone(x: centre, fromTop: 0, containerWidth: width) == .edge
                  && Reveal.zone(x: centre - 170, fromTop: 2, containerWidth: width) == .edge
                  // A notch display keeps the window below the camera housing, and a menu bar that is always
                  // shown stops the pointer above the picture.
                  && Reveal.zone(x: centre, fromTop: -30, containerWidth: width) == .edge,
                  "The top-centre edge was not recognised")
        try check(Reveal.zone(x: centre, fromTop: 8, containerWidth: width) == .toolbar
                  && Reveal.zone(x: centre + 250, fromTop: 0, containerWidth: width) == .toolbar
                  && Reveal.zone(x: centre, fromTop: Reveal.toolbarTop + Reveal.toolbarHeight, containerWidth: width) == .toolbar,
                  "The space around the toolbar does not keep it")
        try check(Reveal.zone(x: 60, fromTop: 0, containerWidth: width) == .elsewhere
                  && Reveal.zone(x: width - 60, fromTop: 0, containerWidth: width) == .elsewhere
                  && Reveal.zone(x: centre, fromTop: 160, containerWidth: width) == .elsewhere
                  // A display arranged above this one.
                  && Reveal.zone(x: centre, fromTop: -400, containerWidth: width) == .elsewhere,
                  "The corners of the picture, its middle or another display answered")
        try check(Reveal.zone(x: .nan, fromTop: 0, containerWidth: width) == .elsewhere
                  && Reveal.zone(x: centre, fromTop: .infinity, containerWidth: width) == .elsewhere
                  && Reveal.zone(x: 0, fromTop: 0, containerWidth: 0) == .elsewhere, "Unusable geometry answered")
    }

    run("The full-screen toolbar comes once the pointer rests at the edge and leaves a moment after the pointer does") {
        var reveal = Reveal()
        // Passing over the edge, and coming back to it, each start the wait again.
        try check(!reveal.sample(.edge, buttonPressed: false, now: 0) && !reveal.sample(.edge, buttonPressed: false, now: 0.2)
                  && !reveal.sample(.elsewhere, buttonPressed: false, now: 0.25) && !reveal.sample(.edge, buttonPressed: false, now: 0.3)
                  && !reveal.sample(.edge, buttonPressed: false, now: 0.55) && !reveal.revealed, "A pointer passing by brought the toolbar")
        try check(reveal.sample(.edge, buttonPressed: false, now: 0.3 + Reveal.dwell + 0.01) && reveal.revealed,
                  "A pointer resting at the edge did not bring the toolbar")
        // On the toolbar, on the way to it or back at the edge it stays, however long.
        for (index, zone) in [Reveal.Zone.toolbar, .edge, .toolbar, .toolbar].enumerated() {
            try check(!reveal.sample(zone, buttonPressed: index == 2, now: 10 + Double(index) * 30) && reveal.revealed,
                      "The toolbar left while the pointer was on it")
        }
        // A short trip away is forgiven; staying away is not.
        try check(!reveal.sample(.elsewhere, buttonPressed: false, now: 200) && !reveal.sample(.elsewhere, buttonPressed: false, now: 200.5)
                  && !reveal.sample(.toolbar, buttonPressed: false, now: 200.6)
                  && !reveal.sample(.elsewhere, buttonPressed: false, now: 201) && !reveal.sample(.elsewhere, buttonPressed: false, now: 201.7)
                  && reveal.revealed, "The toolbar left before the pointer had been away long enough")
        try check(reveal.sample(.elsewhere, buttonPressed: false, now: 201 + Reveal.linger + 0.01) && !reveal.revealed,
                  "The toolbar stayed after the pointer left")
        // Dragging something to the edge never brings it, and the wait starts once the button is up.
        for step in 0..<20 {
            try check(!reveal.sample(.edge, buttonPressed: true, now: 300 + Double(step) * 0.1), "A drag to the edge brought the toolbar")
        }
        try check(!reveal.sample(.edge, buttonPressed: false, now: 302) && !reveal.sample(.edge, buttonPressed: false, now: 302.2)
                  && reveal.sample(.edge, buttonPressed: false, now: 302.31), "The wait did not start when the button was released")
        // Leaving full screen takes it away at once, and an unusable clock changes nothing.
        try check(reveal.hide() && !reveal.revealed && !reveal.hide(), "Hiding did not report its change once")
        try check(!reveal.sample(.edge, buttonPressed: false, now: .nan) && !reveal.sample(.edge, buttonPressed: false, now: 400)
                  && !reveal.sample(.edge, buttonPressed: false, now: .infinity) && !reveal.revealed, "An unusable clock brought the toolbar")
    }

    run("A full-screen toolbar wider than the space kept around it stays while the pointer is over its ends") {
        let width: CGFloat = 1728
        let centre = width / 2
        // Unmeasured, narrow or unusable widths keep the space as it was.
        for toolbar in [CGFloat(0), 560, 624, -40, .nan, .infinity] {
            try check(Reveal.zone(x: centre + 330, fromTop: 70, containerWidth: width, toolbarWidth: toolbar) == .toolbar
                      && Reveal.zone(x: centre - 331, fromTop: 70, containerWidth: width, toolbarWidth: toolbar) == .elsewhere,
                      "A toolbar of width \(toolbar) changed the space that keeps it")
        }
        // 700 pt reach 350 pt from the centre; the ends and 18 pt beside them keep the toolbar.
        try check(Reveal.zone(x: centre + 350, fromTop: 70, containerWidth: width, toolbarWidth: 700) == .toolbar
                  && Reveal.zone(x: centre - 350, fromTop: 70, containerWidth: width, toolbarWidth: 700) == .toolbar
                  && Reveal.zone(x: centre + 368, fromTop: 70, containerWidth: width, toolbarWidth: 700) == .toolbar
                  && Reveal.zone(x: centre + 369, fromTop: 70, containerWidth: width, toolbarWidth: 700) == .elsewhere,
                  "The ends of a wide toolbar did not keep it")
        // Neither the edge that brings the toolbar nor the depth below it grows with it.
        try check(Reveal.zone(x: centre + 180, fromTop: 0, containerWidth: width, toolbarWidth: 900) == .edge
                  && Reveal.zone(x: centre + 181, fromTop: 0, containerWidth: width, toolbarWidth: 900) == .toolbar
                  && Reveal.zone(x: centre, fromTop: 111, containerWidth: width, toolbarWidth: 900) == .elsewhere,
                  "A wide toolbar widened the edge or deepened the space below it")
    }

    run("Full-screen toolbar metrics enforce 8-item cap, 2-per-column layout, persistence, and pinned-capsule gating") {
        // Default selection (when nothing was saved yet) uses 4 metrics -> 2 columns of 2.
        let defaults = FullScreenToolbarMetricsConfig(rawValues: nil)
        try check(defaults.enabled == FullScreenToolbarMetricsConfig.defaultEnabled
                  && defaults.enabled.count == 4
                  && defaults.columns == [[.latency, .frameRate], [.traffic, .duration]]
                  && defaults.canEnableMore
                  && defaults.isDefault,
                  "Default toolbar metrics config did not match expected 2x2 layout")

        // Explicit empty persisted array stays empty rather than silently restoring defaults.
        let empty = FullScreenToolbarMetricsConfig(rawValues: [])
        try check(empty.enabled.isEmpty && empty.columns.isEmpty && empty.canEnableMore && !empty.isDefault,
                  "Explicitly cleared toolbar metrics did not stay empty")

        // Unknown keys and duplicates normalize deterministically into canonical order up to 8 metrics (4 columns of 2).
        let noisy = FullScreenToolbarMetricsConfig(rawValues: [
            "resolution", "unknownMetric", "latency", "latency", "transport", "loss", "traffic", "frameRate", "duration", "sessionTraffic"
        ])
        try check(noisy.enabled.count == 8
                  && noisy.enabled == [.latency, .frameRate, .traffic, .loss, .duration, .transport, .sessionTraffic, .resolution]
                  && noisy.columns == [
                      [.latency, .frameRate], [.traffic, .loss], [.duration, .transport], [.sessionTraffic, .resolution]
                  ]
                  && !noisy.canEnableMore,
                  "Noisy persisted toolbar metrics did not normalize into 8 items across 4 columns")
        try check(FullScreenToolbarMetricsConfig(rawValues: noisy.rawValues) == noisy,
                  "Toolbar metrics rawValues did not round-trip")

        // Interactive toggling: 1..8 chunk into 2-per-column (up to 4 columns); disabling frees a slot.
        var config = FullScreenToolbarMetricsConfig(enabled: [])
        let sequence: [FullScreenToolbarMetric] = [
            .resolution, .latency, .sessionTraffic, .loss, .frameRate, .traffic, .duration, .transport
        ]
        for (index, metric) in sequence.enumerated() {
            try check(config.setEnabled(metric, true), "Failed to enable metric \(index + 1)")
            let count = index + 1
            let expectedCols = (count + 1) / 2
            try check(config.enabled.count == count && config.columns.count == expectedCols
                      && config.columns.allSatisfy { (1...2).contains($0.count) }
                      && config.columns.flatMap { $0 } == config.enabled,
                      "Column grouping broke for count \(count): \(config.columns)")
        }
        try check(!config.canEnableMore && config.setEnabled(.duration, true) && config.enabled.count == 8,
                  "Full 8-metric configuration did not report full capacity cleanly")
        try check(config.setEnabled(.loss, false) && config.canEnableMore && config.enabled.count == 7
                  && config.columns.count == 4 && config.columns.last?.count == 1
                  && config.setEnabled(.loss, true) && !config.canEnableMore && config.enabled.count == 8,
                  "Disabling and re-enabling a metric did not update columns cleanly")
        config.resetToDefault()
        try check(config == defaults, "resetToDefault did not restore default toolbar metrics")

        // Integration gate: only true when immersive + pinned + visible + statistics on + single-row capsule.
        try check(FullScreenToolbarMetricsConfig.shouldIntegrateInToolbar(
            immersive: true, toolbarPinned: true, toolbarVisible: true, showStatistics: true, compactStyle: true),
            "Pinned full-screen toolbar with compact statistics did not integrate")
        let negativeCases: [(Bool, Bool, Bool, Bool, Bool)] = [
            (false, true, true, true, true),
            (true, false, true, true, true),
            (true, true, false, true, true),
            (true, true, true, false, true),
            (true, true, true, true, false),
        ]
        for (immersive, pinned, visible, stats, compact) in negativeCases {
            try check(!FullScreenToolbarMetricsConfig.shouldIntegrateInToolbar(
                immersive: immersive, toolbarPinned: pinned, toolbarVisible: visible,
                showStatistics: stats, compactStyle: compact),
                "Toolbar integration triggered unexpectedly for (\((immersive, pinned, visible, stats, compact)))")
        }
    }
}
