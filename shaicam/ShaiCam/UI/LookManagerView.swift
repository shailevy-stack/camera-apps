import SwiftUI

/// Presets and LUTs in one place: switch looks on/off for the camera strip, reorder them
/// (press and drag), rename, delete, import LUTs.
struct LookManagerView: View {
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var edits: EditStore
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var renameTarget: UUID?
    @State private var renameText = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Done") { dismiss() }
                    .font(.system(size: 14))
                    .foregroundStyle(Color(hex: 0xBDBDBD))
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.leading, 10)
                Spacer()
                CapsLabel(text: "LOOKS", color: Theme.text, size: 11)
                Spacer()
                Button { importing = true } label: {
                    Image(systemName: "plus").font(.system(size: 17, weight: .light))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(Theme.text)
                .padding(.trailing, 8)
                .accessibilityLabel("Import LUT")
            }
            .frame(height: 56)

            GuideTip(key: ApparatGuide.looksTipKey, text: ApparatGuide.looksTip, style: ApparatGuide.style)
                .padding(.bottom, 6)

            List {
                Section {
                    ForEach(edits.presets) { p in
                        row(id: "p:\(p.id.uuidString)", title: p.name,
                            subtitle: p.groups.map(\.label).joined(separator: " · "))
                            .contextMenu {
                                Button("Rename…") { renameTarget = p.id; renameText = p.name }
                                Button("Delete", role: .destructive) { edits.deletePreset(p.id) }
                            }
                    }
                    .onMove { edits.movePresets(from: $0, to: $1) }
                    .onDelete { idx in idx.map { edits.presets[$0].id }.forEach(edits.deletePreset) }
                    if edits.presets.isEmpty {
                        Text("Save presets from Process › Presets.")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                            .listRowBackground(Theme.bg)
                    }
                } header: { CapsLabel(text: "PRESETS") }

                Section {
                    let list = edits.ordered(luts.entries)
                    ForEach(list) { e in
                        row(id: "l:\(e.id)", title: e.title, subtitle: e.inputSpace.label)
                            .contextMenu {
                                Picker("Input space", selection: Binding(
                                    get: { e.inputSpace },
                                    set: { luts.setSpace($0, for: e.id) })) {
                                    ForEach(LUTInputSpace.allCases) { Text($0.label).tag($0) }
                                }
                                Button("Delete", role: .destructive) { luts.delete(e.id) }
                            }
                    }
                    .onMove { edits.moveLUTs(luts.entries, from: $0, to: $1) }
                    .onDelete { idx in idx.map { list[$0].id }.forEach(luts.delete) }
                } header: { CapsLabel(text: "LUTS") }

                Section {
                    EmptyView()
                } footer: {
                    Text("Switched-off looks don't show in the camera's strip. Press and drag to reorder, swipe to delete, long-press for more. Add LUTs with + or by AirDropping .cube files. A look's strength is set on the camera: hold its tile, then slide up or down.")
                        .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $importing, allowedContentTypes: [LUTStore.cubeType],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { luts.importFiles(urls) }
        }
        .alert("Rename preset", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("Name", text: $renameText)
            Button("Save") { if let id = renameTarget { edits.renamePreset(id, to: renameText) }; renameTarget = nil }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .alert("Couldn't import", isPresented: Binding(
            get: { luts.lastError != nil },
            set: { if !$0 { luts.lastError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(luts.lastError ?? "")
        }
        .onAppear { luts.rescan() }
    }

    private func row(id: String, title: String, subtitle: String) -> some View {
        let active = edits.isActive(id)
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title.uppercased())
                    .font(.system(size: 13, weight: .medium)).tracking(0.6)
                    .foregroundStyle(active ? Theme.text : Theme.secondary)
                if !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            Spacer()
            Toggle("", isOn: Binding(get: { active }, set: { edits.setActive(id, $0) }))
                .labelsHidden()
                .tint(Theme.accent)
        }
        .padding(.vertical, 4)
        .listRowBackground(Theme.bg)
        .listRowSeparatorTint(Theme.hairline)
    }
}
