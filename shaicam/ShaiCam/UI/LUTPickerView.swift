import SwiftUI

struct LUTPickerView: View {
    @EnvironmentObject private var luts: LUTStore
    @EnvironmentObject private var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Done") { dismiss() }
                    .font(.system(size: 14))
                    .foregroundStyle(Color(hex: 0xBDBDBD))
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.leading, 10)
                Spacer()
                CapsLabel(text: "LUTS", color: Theme.text, size: 11)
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

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    CapsLabel(text: "INTENSITY")
                    Spacer()
                    Text("\(Int(luts.intensity * 100))%")
                        .font(.system(size: 15, weight: .light).monospacedDigit())
                        .foregroundStyle(Theme.text)
                }
                HairlineSlider(value: $luts.intensity)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            Spacer().frame(height: 12)

            ScrollView {
                VStack(spacing: 0) {
                    row(title: "None", subtitle: nil, selected: luts.selectedID == nil) { luts.select(nil) }
                    ForEach(luts.entries) { entry in
                        row(title: entry.title.uppercased(), subtitle: entry.inputSpace.label,
                            selected: luts.selectedID == entry.id) { luts.select(entry.id) }
                            .contextMenu {
                                Picker("Input space", selection: Binding(
                                    get: { entry.inputSpace },
                                    set: { luts.setSpace($0, for: entry.id) })) {
                                    ForEach(LUTInputSpace.allCases) { Text($0.label).tag($0) }
                                }
                                Button(role: .destructive) { luts.delete(entry.id) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                }
                .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }

                Text("AirDrop .cube files to your phone, or add them in Files › ShaiCam › LUTs. Long-press a LUT for its input space or to delete it.")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondary)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .padding(.top, 26)
        }
        .background(Theme.bg.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $importing, allowedContentTypes: [LUTStore.cubeType],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { luts.importFiles(urls) }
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

    private func row(title: String, subtitle: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 15, weight: selected ? .regular : .light))
                        .foregroundStyle(Theme.text)
                    if let subtitle {
                        Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    }
                }
                Spacer()
                Circle().fill(selected ? Theme.accent : Color.clear).frame(width: 6, height: 6)
            }
            .padding(.horizontal, 16)
            .frame(height: 60)
            .background(selected ? Color(hex: 0x121212) : Color.clear)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
