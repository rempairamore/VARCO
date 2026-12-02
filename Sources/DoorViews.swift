import SwiftUI

/// The lamp of a door: green only for a watched door that was found open, red only
/// for one that was found closed, grey for a door nobody is watching.
struct DoorLamp: View {
    @ObservedObject var monitor: DoorMonitor
    let profile: Profile

    var body: some View {
        let status = monitor.states[profile.id] ?? .inactive
        let watched = profile.checksEnabled && status != .inactive
        let color: Color = !watched ? .gray : status == .open ? Theme.okFill : (status == .checking ? Theme.caution : Theme.error)
        let summary = DoorSummary.text(profile, status: status, issue: monitor.issues[profile.id], result: monitor.results[profile.id])
        Circle().fill(color).frame(width: 10, height: 10)
            .help(summary)
            .accessibilityLabel("Door: " + summary)
    }
}

/// The state of a door in words, with the time of the last check or of the last
/// "Open now". The colour of the lamp alone would not say it.
struct DoorStatusText: View {
    @ObservedObject var monitor: DoorMonitor
    let profile: Profile

    var body: some View {
        let status = monitor.states[profile.id] ?? .inactive
        let summary = DoorSummary.text(profile, status: status, issue: monitor.issues[profile.id], result: monitor.results[profile.id])
        Text(summary).help(summary)
    }
}

/// "Stop monitoring", shown only while a door with periodic checks is monitored. The
/// knock button starts the monitor again.
struct StopMonitoringButton: View {
    @ObservedObject var monitor: DoorMonitor
    let profile: Profile

    var body: some View {
        if profile.checksEnabled && monitor.isMonitoring(profile.id) {
            Button("Stop monitoring") { monitor.stop(profile.id) }
                .help("Stop monitoring " + profile.name)
                .accessibilityLabel("Stop monitoring " + profile.name)
        }
    }
}
