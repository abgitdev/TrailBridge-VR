import SwiftUI
import BasaltBottleKit
import BasaltManagerKit

struct OpenVRSupportSheet: View {
    let profile: LaunchProfile
    @ObservedObject var model: BasaltAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var targets = [URL]()
    @State private var selected: URL?
    @State private var error: String?
    @State private var isBusy = false
    @State private var architecture: OpenCompositeArchitecture?
    @State private var installed = false
    @State private var runtimeConfigured = false
    @State private var details = false
    @State private var inspectedTargets = false
    @State private var prefersOpenXR = false

    private var locked: Bool { isBusy || model.sessionState.isActive }
    private var enabled: Bool { runtimeConfigured || installed }
    private var canToggle: Bool { runtimeConfigured || (selected != nil && (installed || architecture == .x64)) }
    private var status: String {
        if !inspectedTargets { return L(.openVRNotChecked) }
        if error != nil { return L(.openVRUnavailable) }
        if prefersOpenXR { return L(.openVRNotNeeded) }
        if runtimeConfigured { return installed ? L(.environmentInstalled) : L(.environmentNotInstalled) }
        if targets.isEmpty { return L(.openVRNotNeeded) }
        if selected == nil { return L(.openVRSelectDLL) }
        return installed ? L(.environmentInstalled) : L(.environmentNotInstalled)
    }

    var body: some View {
        SheetScaffold(symbol: "puzzlepiece.extension", title: L(.openVRTitle), subtitle: model.gameTitle(forProfile: profile.name)) {
            Form {
                Section {
                    HStack {
                        Chip(text: isBusy ? L(.openVRProgress) : status,
                             kind: isBusy ? .progress : error != nil ? .failed
                             : !inspectedTargets ? .unverified : installed ? .success : !prefersOpenXR && selected == nil && !targets.isEmpty ? .warning : .neutral)
                        Spacer(minLength: 8)
                        if !prefersOpenXR { LearningHelpBadgeButton(badge: .openVR) }
                    }
                    if !prefersOpenXR {
                        supportToggle
                    }
                    Text(L(prefersOpenXR ? .openVRUseOpenXR : .openVRExplanation))
                        .tbFormFooterStyle()
                    // Steam started by the app keeps the switch locked, and
                    // closing its window only hides it: say so and offer Stop.
                    if model.sessionState.isActive && !isBusy && (!prefersOpenXR || details) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(L(.openVRLockedWhileRunning))
                                .foregroundStyle(TB.warningText)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button(L(.commonStop)) { model.stop() }
                                .buttonStyle(TBQuietButtonStyle(compact: true))
                                .fixedSize()
                        }
                    }
                    if !prefersOpenXR, targets.count > 1, let selected {
                        Text(L(.openVRSelected, relativePath(selected)))
                            .tbFormFooterStyle()
                    }
                    if architecture == .x86 && !installed && !runtimeConfigured && !prefersOpenXR {
                        Text(L(.openVR32Bit))
                            .foregroundStyle(TB.warningText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if targets.isEmpty && !runtimeConfigured && !prefersOpenXR && error == nil {
                        Text(L(.openVRNoDLL))
                            .tbFormFooterStyle()
                    }
                }
                DisclosureGroup(L(.commonDetails), isExpanded: $details) {
                    LabeledContent(L(.openVRStatus), value: status)
                    if prefersOpenXR { supportToggle }
                    if !targets.isEmpty {
                        Picker(L(.openVRGameDLL), selection: $selected) {
                            Text(L(.openVRChooseDLL)).tag(URL?.none)
                            ForEach(targets, id: \.self) { target in
                                Text(relativePath(target)).tag(URL?.some(target))
                            }
                        }
                        .disabled(locked)
                        if targets.count > 1 {
                            Text(L(.openVRMultipleDLLs))
                                .tbFormFooterStyle()
                        }
                        if let selected {
                            PathText(path: relativePath(selected))
                        }
                        if let architecture {
                            LabeledContent(L(.openVRArchitecture), value: architecture.rawValue)
                        }
                    }
                    if selected != nil {
                        Text(L(.openVRRestore))
                            .tbFormFooterStyle()
                    }
                }
                if let error {
                    DisclosureGroup(L(.commonDetails)) {
                        Text(error).foregroundStyle(TB.dangerText).textSelection(.enabled)
                    }
                }
            }
            .tbGroupedForm()
        } actions: {
            Spacer()
            Button(L(.sheetDone)) { dismiss() }
                .keyboardShortcut(.cancelAction).buttonStyle(TBPrimaryButtonStyle()).disabled(isBusy)
        }
        .frame(width: 700, height: 560)
        .interactiveDismissDisabled(isBusy)
        .onAppear { refresh() }
        .onChange(of: selected) { _, _ in
            inspectSelection()
        }
    }

    private var supportToggle: some View {
        Toggle(isOn: Binding(get: { enabled }, set: { enabled in
            if enabled { install() } else { uninstall() }
        })) {
            Text(L(.openVRTitle)).font(TB.Typography.cardTitle)
            Text(enabled ? L(.openVROn) : L(.streamFilterOff)).foregroundStyle(TB.textSecondary)
        }
        .toggleStyle(.switch)
        .controlSize(.large)
        .padding(.vertical, 8)
        .disabled(locked || !canToggle)
    }

    private func relativePath(_ url: URL) -> String {
        guard let bottle = model.bottles.first(where: { $0.name == profile.bottleName }) else {
            return url.lastPathComponent
        }
        let prefix = URL(fileURLWithPath: bottle.prefixPath).standardizedFileURL.path + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.lastPathComponent
    }

    private func refresh() {
        prefersOpenXR = model.manager.usesUnityOpenXR(profileName: profile.name)
        defer { inspectedTargets = true }
        do {
            let saved = try model.manager.loadProfile(profile.name)
            runtimeConfigured = saved.openCompositeRuntimeArchitecture != nil
            if runtimeConfigured {
                targets = (try? model.manager.openVRTargets(profileName: profile.name)) ?? []
            } else {
                targets = try model.manager.openVRTargets(profileName: profile.name)
            }
            let installedTarget = runtimeConfigured ? nil : targets.first {
                (try? model.manager.isOpenComposite(at: $0)) == true
            }
            if let selected, !targets.contains(selected) { self.selected = nil }
            if selected == nil {
                selected = installedTarget ?? targets.first
            }
            error = nil
            inspectSelection()
            if installedTarget != nil || installed { prefersOpenXR = false }
        } catch { self.error = error.localizedDescription }
    }

    private func inspectSelection() {
        architecture = nil
        installed = false
        error = nil
        do {
            let saved = try model.manager.loadProfile(profile.name)
            runtimeConfigured = saved.openCompositeRuntimeArchitecture != nil
            if let runtimeArchitecture = saved.openCompositeRuntimeArchitecture {
                architecture = runtimeArchitecture
                installed = try model.manager.isOpenCompositeRuntimeInstalled(profileName: profile.name)
            } else if let selected {
                installed = try model.manager.isOpenComposite(at: selected)
                architecture = try OpenCompositeArchitecture.dllArchitecture(in: Data(contentsOf: selected))
            }
        } catch { self.error = error.localizedDescription }
    }

    private func install() {
        guard let selected, !locked else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            do {
                try await model.installOpenComposite(profileName: profile.name, target: selected)
                refresh()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func uninstall() {
        guard !locked else { return }
        do {
            try OpenVRAutoSetup.uninstall(profileName: profile.name, targetDLL: selected, manager: model.manager)
            refresh()
        } catch { self.error = error.localizedDescription }
    }
}
