import SwiftUI

struct ConfigurationEditor: View {
    @EnvironmentObject var model: Model
    @Environment(\.dismiss) var dismiss
    let profile: Profile
    @State private var text = ""
    @State private var ready = false
    @State private var error = ""
    /// The line the last refused save pointed at.
    @State private var focus: PlainTextEditor.Focus?
    @State private var requests = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(profile.name).font(.headline)
            PlainTextEditor(text: $text, editable: ready, focus: focus, label: "VPN configuration")
                .frame(minWidth: 520, maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
            if !error.isEmpty {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            HStack {
                Text("Checked on save with the rules of the VPN service.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save configuration") { save() }.disabled(!ready).keyboardShortcut(.defaultAction)
            }
        }.padding(20)
        .frame(minWidth: 600, idealWidth: 760, maxWidth: .infinity, minHeight: 440, idealHeight: 580, maxHeight: .infinity)
        .background(ResizableSheet())
        .draculaSurface()
        .onAppear {
            do {
                text = try ConfigurationCheck.text(of: Data(contentsOf: URL(fileURLWithPath: profile.path)))
                ready = true
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save() {
        do {
            try model.storeConfiguration(profile, text: text)
            dismiss()
        } catch let problem as ConfigurationProblem {
            error = problem.localizedDescription
            // A problem inside a file the profile names has no line of its own to show:
            // the line is the one that names the file.
            if let line = problem.line {
                requests += 1
                focus = PlainTextEditor.Focus(line: line, request: requests)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
