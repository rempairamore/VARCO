import Foundation

// What the installed package put in the protected runtime, and how that compares with
// Homebrew. Root runs the packaged copy of the VPN engines, never the Homebrew one, so
// the versions that matter are the ones of manifest.json (Service/package-runtime.py).
// Foundation only, so that Tests/InterfaceCheck.swift can compile this file.

/// manifest.json of the runtime. Only what the app shows is read; the file is data.
struct RuntimeManifest: Decodable, Equatable {
    struct Engine: Decodable, Equatable {
        /// `openvpn` or `wireguard`.
        let engine: String
        let formula: String?
        let version: String?
    }

    let engines: [Engine]

    static let directory = "/Library/PrivilegedHelperTools/local.varcovpn.runtime"

    init?(data: Data) {
        guard let read = try? JSONDecoder().decode(RuntimeManifest.self, from: data) else { return nil }
        self = read
    }

    /// The program of the runtime that makes an engine usable, as Model checks it.
    static func executable(for kind: Kind, in directory: String = RuntimeManifest.directory) -> String {
        directory + "/bin/" + (kind == .openvpn ? "openvpn" : "wg-quick")
    }
}

/// One look at the runtime. It reads files: take it away from the main thread.
struct RuntimeSnapshot: Equatable {
    /// Nil when the runtime has no manifest: nothing is installed, or a package older
    /// than the manifest is.
    var manifest: RuntimeManifest?
    /// Which engines can be started.
    var present: Set<Kind>

    static func take(from directory: String = RuntimeManifest.directory) -> RuntimeSnapshot {
        let files = FileManager.default
        let data = files.contents(atPath: directory + "/manifest.json")
        let present = [Kind.openvpn, Kind.wireguard].filter {
            files.isExecutableFile(atPath: RuntimeManifest.executable(for: $0, in: directory))
        }
        return RuntimeSnapshot(manifest: data.flatMap { RuntimeManifest(data: $0) }, present: Set(present))
    }
}

/// What Settings says about one VPN engine: what VARCO runs, and what to do when
/// Homebrew has something else.
struct EngineStatus: Equatable {
    let kind: Kind
    /// The engine is in the runtime and can be started.
    let included: Bool
    /// What is installed with VARCO, such as `openvpn 2.6.14`.
    let summary: String
    /// What to do, when there is something to do.
    let hint: String?

    /// The Homebrew formulas an engine is packaged from.
    static func formulas(_ kind: Kind) -> [String] {
        kind == .openvpn ? ["openvpn"] : ["wireguard-tools", "wireguard-go"]
    }

    /// The one remedy: the runtime changes only when a new package is installed.
    private static let rebuild = "build VARCO again and install the new package"

    /// `homebrew` holds the versions `brew list --versions` reports, by formula; a
    /// formula with several installed versions lists them separated by commas.
    init(kind: Kind, runtime: RuntimeSnapshot, homebrew: [String: String]) {
        self.kind = kind
        included = runtime.present.contains(kind)
        let needed = EngineStatus.formulas(kind)
        guard included else {
            summary = "Not included"
            if needed.allSatisfy({ homebrew[$0] != nil }) {
                hint = "Homebrew has it: " + EngineStatus.rebuild + " to include it."
            } else {
                hint = "Install it with Homebrew (brew install " + needed.joined(separator: " ") + "), then "
                    + EngineStatus.rebuild + "."
            }
            return
        }
        // The manifest lists every program of the engine; a formula is named once.
        var packaged: [(formula: String, version: String)] = []
        for entry in runtime.manifest?.engines ?? [] where entry.engine == kind.rawValue {
            guard let formula = entry.formula, let version = entry.version,
                  !packaged.contains(where: { $0.formula == formula }) else { continue }
            packaged.append((formula, version))
        }
        guard !packaged.isEmpty else {
            summary = "Included"
            hint = "This installation does not record its versions. To see them, " + EngineStatus.rebuild + "."
            return
        }
        summary = packaged.map { $0.formula + " " + $0.version }.joined(separator: ", ")
        let changed = packaged.compactMap { item -> String? in
            guard let installed = homebrew[item.formula] else { return nil }
            let versions = installed.components(separatedBy: ", ")
            return versions.contains(item.version) ? nil : item.formula + " " + installed
        }
        hint = changed.isEmpty ? nil
            : "Homebrew now has " + changed.joined(separator: " and ") + ". VARCO keeps using its own copy: "
                + EngineStatus.rebuild + " to use the Homebrew one."
    }
}

/// The version of the app, as its bundle states it.
enum AppVersion {
    /// `0.7.3 (17)`, from the Info.plist of the bundle. Build.command gives the VPN
    /// service the same text (`serviceVersion`), and Connect compares the two.
    static func number(_ info: [String: Any]?) -> String {
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        if version.isEmpty { return "" }
        return version + (build.isEmpty ? "" : " (" + build + ")")
    }
}
