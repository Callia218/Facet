// SPDX-License-Identifier: GPL-3.0-only
//
//  CarIconTool.swift
//  真·改应用图标：直接重编目标 app 的 Assets.car（CoreUI 写入器）+ apfs 写回 + 清缓存。
//  列表（左图标右名字）→ 选 app → 选新图（浅色/暗色）→ 应用。
//
//  写入链路按 iOS 27.2.1 CoreUI 真实 selector 实现，真机行为以 Facet 日志为准。
//  暗色（UIAppearanceDark）写入待浅色跑通后接 key 层。
//

import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import ImageIO

extension Notification.Name {
    static let carIconApplied = Notification.Name("FacetCarIconApplied")
}

struct CarIconTool: View {
    @ObservedObject private var krwAccess = KRWAccessManager.shared
    @EnvironmentObject private var model: AppModel
    // Set whenever an icon is applied/restored without respringing, so the user
    // can change several icons and reload them all with a single respring.
    @AppStorage("facet.caricon.pendingRespring") private var pendingRespring = false

    struct CarApp: Identifiable {
        let bundleID: String, name: String, hasCar: Bool, hasLoose: Bool
        var id: String { bundleID }
    }
    @State private var apps: [CarApp] = []
    @State private var appsLoaded = false
    @State private var search = ""
    @State private var pickingPack = false
    @State private var importing = false
    @State private var importProgress = ""
    @State private var packItems: [CarIconPackItem] = []
    @State private var packIgnored = 0
    @State private var showPackSheet = false
    @State private var feedback: ToolOperationFeedback?
    @State private var appliedIDs: Set<String> = []

    private var filteredApps: [CarApp] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let base = q.isEmpty ? apps
            : apps.filter { $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q) }
        return base.sorted {
            $0.hasCar != $1.hasCar ? $0.hasCar
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    var body: some View {
        KRWAccessGate {
            List {
                if pendingRespring {
                    Section {
                        Button {
                            pendingRespring = false
                            model.respring()
                        } label: {
                            Label(L("Refresh Home Screen now (one respring)"),
                                  systemImage: "arrow.clockwise.circle.fill")
                                .font(.headline)
                        }
                    } footer: {
                        Text(L("You changed one or more icons. They are already saved — refresh once to reload them all at the same time."))
                    }
                }
                Section {
                    Button {
                        pickingPack = true
                    } label: {
                        Label(L("Import icon pack (.zip)"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(!appsLoaded || apps.isEmpty || importing)
                    if importing {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(importProgress.isEmpty ? L("Importing icon pack…") : importProgress)
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text(L("Import a SnowBoard/Anemone-style .zip containing IconBundles/<Bundle ID>.png. Only installed apps whose icon is in Assets.car are matched; the icon is written to the light appearance."))
                }
                if let feedback {
                    Section { ToolFeedbackRow(feedback: feedback) }
                }
                Section {
                    if !appsLoaded {
                        HStack { ProgressView(); Text(L("Loading installed apps…")).foregroundStyle(.secondary) }
                    } else if filteredApps.isEmpty {
                        Text(L("No installed apps found.")).foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredApps) { app in
                            NavigationLink {
                                CarIconDetailView(bundleID: app.bundleID, appName: app.name)
                            } label: {
                                HStack(spacing: 12) {
                                    CarAppIcon(bundleID: app.bundleID).frame(width: 44, height: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(app.name.isEmpty ? app.bundleID : app.name)
                                        Text(app.bundleID).font(.caption.monospaced())
                                            .foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    if appliedIDs.contains(app.bundleID) {
                                        Label(L("Icon modified"), systemImage: "checkmark.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.green)
                                    }
                                    if !app.hasCar {
                                        Text(app.hasLoose ? L("loose PNG") : L("no CAR"))
                                            .font(.caption2).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .disabled(!app.hasCar && !app.hasLoose)
                        }
                    }
                } footer: {
                    Text(L("Pick an app, then replace its real icon by rebuilding its Assets.car. Apps without an Assets.car are not supported."))
                }
            }
            .searchable(text: $search, prompt: L("Search apps"))
            .task { await loadApps() }
            .fileImporter(isPresented: $pickingPack, allowedContentTypes: [.zip],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { importPack(url) }
                case .failure(let error):
                    feedback = ToolOperationFeedback(
                        kind: .error,
                        title: L("Could not read icon pack"),
                        detail: error.localizedDescription)
                }
            }
            .sheet(isPresented: $showPackSheet) {
                CarIconPackImportView(items: packItems, ignored: packIgnored) { selected in
                    showPackSheet = false
                    applyPack(selected)
                }
            }
            .onAppear {
                appliedIDs = CarIconApply.appliedBundleIDs()
            }
            .onReceive(NotificationCenter.default.publisher(for: .carIconApplied)) { _ in
                appliedIDs = CarIconApply.appliedBundleIDs()
            }
        }
        .navigationTitle(L("Modify App Icon"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func loadApps() async {
        guard !appsLoaded else { return }
        let list = await Task.detached(priority: .userInitiated) { () -> [CarApp] in
            FacetCarIconListApps().compactMap { d in
                guard let bid = d["bundleID"] as? String else { return nil }
                return CarApp(bundleID: bid,
                              name: (d["name"] as? String) ?? bid,
                              hasCar: (d["hasCar"] as? NSNumber)?.boolValue ?? false,
                              hasLoose: (d["hasLoose"] as? NSNumber)?.boolValue ?? false)
            }
        }.value
        apps = list
        appsLoaded = true
    }

    private func importPack(_ url: URL) {
        guard !importing else { return }
        importing = true
        feedback = nil
        importProgress = L("Reading icon pack…")
        let installed = apps.filter { $0.hasCar || $0.hasLoose }
        Task { @MainActor in
            do {
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try CarIconPackReader.read(url: url, apps: installed)
                }.value
                importing = false
                importProgress = ""
                guard !outcome.items.isEmpty else {
                    feedback = ToolOperationFeedback(
                        kind: .warning,
                        title: L("No matching apps found"),
                        detail: String(format: L("Matched %d apps; ignored %d icons."),
                                       outcome.items.count, outcome.ignored))
                    return
                }
                packItems = outcome.items
                packIgnored = outcome.ignored
                showPackSheet = true
            } catch {
                importing = false
                importProgress = ""
                feedback = ToolOperationFeedback(
                    kind: .error,
                    title: L("Could not read icon pack"),
                    detail: error.localizedDescription)
            }
        }
    }

    private func applyPack(_ items: [CarIconPackItem]) {
        guard !items.isEmpty, !importing else { return }
        importing = true
        importProgress = String(format: L("Applying %d icons…"), items.count)
        feedback = nil
        Task { @MainActor in
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> (applied: Int, warnings: [String], failed: [String],
                       layered: [String]) in
                var applied = 0
                var warnings: [String] = []
                var failed: [String] = []
                var layered: [String] = []
                for item in items {
                    guard let cg = item.image.cgImage else {
                        failed.append(item.name)
                        continue
                    }
                    let result = CarIconApply.apply(bundleID: item.bundleID,
                                                    light: cg, dark: nil)
                    if result.kind == .success {
                        CarIconApply.saveApplied(item.bundleID,
                                                 light: item.image, dark: nil)
                        applied += 1
                        if item.layered {
                            layered.append(item.name)
                        }
                    } else if result.kind == .warning {
                        warnings.append(item.name)
                    } else {
                        failed.append(item.name)
                    }
                }
                return (applied, warnings, failed, layered)
            }.value
            importing = false
            importProgress = ""
            if outcome.applied > 0 {
                pendingRespring = true
            }
            var parts: [String] = []
            if !outcome.failed.isEmpty {
                parts.append(L("Failed: ") + outcome.failed.joined(separator: ", "))
            }
            if !outcome.warnings.isEmpty {
                parts.append(String(format: L("Not verified: %@"),
                                    outcome.warnings.joined(separator: ", ")))
            }
            if !outcome.layered.isEmpty {
                parts.append(String(format: L("Layered icons may not change: %@"),
                                    outcome.layered.joined(separator: ", ")))
            }
            let detail = parts.isEmpty
                ? L("Go back and tap “Refresh Home Screen” to reload all changed icons with one respring.")
                : parts.joined(separator: "\n")
            let allOK = outcome.failed.isEmpty && outcome.warnings.isEmpty &&
                outcome.layered.isEmpty && outcome.applied == items.count
            feedback = ToolOperationFeedback(
                kind: allOK ? .success : .warning,
                title: String(format: L("Applied %d icons"), outcome.applied),
                detail: detail)
        }
    }
}

// MARK: - Detail / apply

struct CarIconDetailView: View {
    let bundleID: String
    let appName: String

    @EnvironmentObject private var model: AppModel
    @AppStorage("facet.caricon.pendingRespring") private var pendingRespring = false
    @State private var lightItem: PhotosPickerItem?
    @State private var lightImage: UIImage?
    @State private var darkItem: PhotosPickerItem?
    @State private var darkImage: UIImage?
    @State private var busy = false
    @State private var feedback: ToolOperationFeedback?
    @State private var iconInfo: [[AnyHashable: Any]]?   // nil = not inspected yet
    @State private var layered = false                   // iOS 26 Liquid Glass layered icon
    @State private var looseSupported = false
    @State private var diagnostics = ""

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    CarAppIcon(bundleID: bundleID).frame(width: 60, height: 60)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appName).font(.headline)
                        Text(bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }

            if let iconInfo, iconInfo.isEmpty {
                if looseSupported {
                    Section {
                        Label(L("This app stores its icon as loose PNG files. Facet will replace those files instead of Assets.car."),
                              systemImage: "photo.on.rectangle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        Label(L("This app's icon is not inside its Assets.car (likely a loose PNG). Editing the car cannot change it."),
                              systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
            } else if layered {
                Section {
                    Label(L("This app uses an iOS 26 layered (Liquid Glass) icon. Replacing it may not fully take effect — support is not guaranteed."),
                          systemImage: "square.3.layers.3d")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }

            Section {
                iconSlot(title: L("Light icon"), image: lightImage, item: $lightItem)
                iconSlot(title: L("Dark icon"), image: darkImage, item: $darkItem)
                Button { apply() } label: {
                    Label(L("Apply icon"), systemImage: "checkmark.circle")
                }
                .disabled(busy || (lightImage == nil && darkImage == nil) ||
                          ((iconInfo?.isEmpty ?? false) && !looseSupported))
            } footer: {
                Text(L("Set a light and/or dark icon, then tap Apply — it saves to this app without respringing. Change as many apps as you want, then refresh once from the list to reload them all. A backup is saved first; use Restore to revert."))
            }

            Section {
                Button { refresh() } label: {
                    Label(L("Refresh icon cache (respring)"), systemImage: "arrow.clockwise")
                }.disabled(busy)
                Button(role: .destructive) { restore() } label: {
                    Label(L("Restore original icon"), systemImage: "arrow.uturn.backward")
                }.disabled(busy)
            } footer: {
                Text(L("If the home screen still shows the old icon, tap Refresh to invalidate the icon cache and respring."))
            }

            if let feedback {
                Section { ToolFeedbackRow(feedback: feedback) }
            }
            if !diagnostics.isEmpty {
                Section {
                    DisclosureGroup(L("Icon diagnostics")) {
                        Text(diagnostics)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                        Button(L("Copy diagnostics")) {
                            UIPasteboard.general.string = diagnostics
                        }
                    }
                }
            }
        }
        .navigationTitle(appName)
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if busy { ProgressView().controlSize(.large) } }
        .task(id: bundleID) {
            let bid = bundleID
            // Restore previously-applied icons into the slots so the page reflects
            // what is currently on this app (persisted across launches).
            if lightImage == nil { lightImage = CarIconApply.loadApplied(bid, dark: false) }
            if darkImage == nil { darkImage = CarIconApply.loadApplied(bid, dark: true) }
            let result = await Task.detached(priority: .userInitiated) {
                (info: CarIconApply.inspect(bundleID: bid),
                 loose: CarIconApply.hasLoose(bundleID: bid),
                 diagnostics: CarIconApply.diagnostics(bundleID: bid))
            }.value
            iconInfo = result.info.icons
            layered = result.info.layered
            looseSupported = result.loose
            diagnostics = result.diagnostics
        }
        .onChange(of: lightItem) { item in load(item) { lightImage = $0 } }
        .onChange(of: darkItem) { item in load(item) { darkImage = $0 } }
    }

    @ViewBuilder
    private func iconSlot(title: String, image: UIImage?, item: Binding<PhotosPickerItem?>) -> some View {
        PhotosPicker(selection: item, matching: .images) {
            HStack(spacing: 12) {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.92))
                        .frame(width: 44, height: 44)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
                Text(title)
                Spacer()
                Text(image == nil ? L("Choose") : L("Change")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func load(_ item: PhotosPickerItem?, into set: @escaping (UIImage) -> Void) {
        guard let item else { return }
        Task {
            if let data = try? await item.loadTransferable(type: Data.self),
               let img = UIImage(data: data) { set(img) }
        }
    }

    private func apply() {
        busy = true; feedback = nil
        let bid = bundleID
        let lightUI = lightImage, darkUI = darkImage
        let light = lightImage?.cgImage
        let dark = darkImage?.cgImage
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                CarIconApply.apply(bundleID: bid, light: light, dark: dark)
            }.value
            busy = false
            if result.kind == .success || result.kind == .warning {
                // Persist the chosen images so the slots still show them next time.
                CarIconApply.saveApplied(bid, light: lightUI, dark: darkUI)
            }
            // The car is already written to disk here. Don't respring per icon —
            // flag a pending refresh so the user can change several icons and
            // reload them all with a single respring from the list page.
            if result.kind == .success {
                pendingRespring = true
                feedback = ToolOperationFeedback(
                    kind: .success,
                    title: L("Icon saved"),
                    detail: L("Change more icons if you like, then go back and tap “Refresh Home Screen” to apply them all with a single respring."))
            } else {
                feedback = result
            }
        }
    }

    private func refresh() {
        busy = true; feedback = nil
        let bid = bundleID
        Task { @MainActor in
            await Task.detached(priority: .userInitiated) {
                FacetCarIconInvalidateIconCache(bid)
            }.value
            busy = false
            pendingRespring = false   // this respring reloads every pending change
            model.respring()   // same respring as the home page
        }
    }

    private func restore() {
        busy = true; feedback = nil
        let bid = bundleID
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                CarIconApply.restore(bundleID: bid)
            }.value
            feedback = result
            busy = false
            if result.kind == .success {
                lightImage = nil; darkImage = nil   // slots reflect the reverted state
                pendingRespring = true              // batch with other changes
            }
        }
    }
}

// MARK: - Apply orchestration (locate → rebuild car → apfs write-back → bust cache)

enum CarIconApply {
    private static var backupDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CarIconOriginals", isDirectory: true)
    }
    private static func backupURL(_ bundleID: String) -> URL {
        backupDir.appendingPathComponent(bundleID + ".car")
    }
    private static var looseBackupDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CarIconLooseOriginals", isDirectory: true)
    }
    private static func looseBackupURL(_ bundleID: String, _ path: String) -> URL {
        looseBackupDir.appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent((path as NSString).lastPathComponent)
    }

    // Persisted copies of the images the user applied, so the detail page can
    // re-show them next launch (otherwise the slots look empty / unchanged).
    private static var appliedDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CarIconApplied", isDirectory: true)
    }
    private static func appliedURL(_ bundleID: String, dark: Bool) -> URL {
        appliedDir.appendingPathComponent("\(bundleID).\(dark ? "dark" : "light").png")
    }
    static func saveApplied(_ bundleID: String, light: UIImage?, dark: UIImage?) {
        try? FileManager.default.createDirectory(at: appliedDir, withIntermediateDirectories: true)
        if let light, let d = light.pngData() { try? d.write(to: appliedURL(bundleID, dark: false), options: .atomic) }
        if let dark, let d = dark.pngData() { try? d.write(to: appliedURL(bundleID, dark: true), options: .atomic) }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .carIconApplied, object: bundleID)
        }
    }
    static func appliedBundleIDs() -> Set<String> {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: appliedDir.path) else { return [] }
        var ids = Set<String>()
        for file in files where file.hasSuffix(".light.png") {
            ids.insert(String(file.dropLast(".light.png".count)))
        }
        return ids
    }
    static func loadApplied(_ bundleID: String, dark: Bool) -> UIImage? {
        guard let d = try? Data(contentsOf: appliedURL(bundleID, dark: dark)) else { return nil }
        return UIImage(data: d)
    }
    private static func clearApplied(_ bundleID: String) {
        try? FileManager.default.removeItem(at: appliedURL(bundleID, dark: false))
        try? FileManager.default.removeItem(at: appliedURL(bundleID, dark: true))
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .carIconApplied, object: bundleID)
        }
    }

    /// Reports the app's AppIcon renditions inside its Assets.car (empty = icon is
    /// not in the car, e.g. a loose PNG, so car editing cannot change it).
    static func inspect(bundleID: String) -> (icons: [[AnyHashable: Any]], layered: Bool) {
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else { return ([], false) }
        let icons = (FacetCarIconInspectIcons(car, nil) ?? []).map { $0 }
        return (icons, FacetCarIconHasLayeredIcon(car))
    }

    static func hasLoose(bundleID: String) -> Bool {
        let paths = FacetCarIconLooseIconPaths(bundleID)
        return !paths.isEmpty
    }

    static func diagnostics(bundleID: String) -> String {
        var lines: [String] = ["bundle: \(bundleID)"]
        if let app = FacetAppBundlePath(bundleID) {
            lines.append("app: \(app)")
        }
        var iconName: NSString?, failure: NSString?
        if let car = FacetCarIconLocate(bundleID, &iconName, &failure) {
            lines.append("car: \(car)")
            lines.append("iconName: \(iconName.map { $0 as String } ?? "-")")
            let icons = FacetCarIconInspectIcons(car, nil) ?? []
            lines.append("renditions: \(icons.count)")
            lines.append("layered: \(FacetCarIconHasLayeredIcon(car))")
            for (index, info) in icons.prefix(24).enumerated() {
                lines.append("  [\(index)] \(info)")
            }
        } else {
            lines.append("car: not found (\(failure.map { $0 as String } ?? "-"))")
        }
        let loose = FacetCarIconLooseIconPaths(bundleID)
        lines.append("loose: \(loose.count)")
        for path in loose.prefix(24) {
            lines.append("  \(path)")
        }
        return lines.joined(separator: "\n")
    }

    static func apply(bundleID: String, light: CGImage?, dark: CGImage?) -> ToolOperationFeedback {
        guard light != nil || dark != nil else { return err(L("No icon selected"), nil) }
        var iconName: NSString?, failure: NSString?
        let car = FacetCarIconLocate(bundleID, &iconName, &failure)
        let carHasIcons = car.map { !(FacetCarIconInspectIcons($0, nil) ?? []).isEmpty } ?? false
        if !carHasIcons && hasLoose(bundleID: bundleID) {
            return applyLoose(bundleID: bundleID, light: light, dark: dark)
        }
        guard let car else {
            return err(L("Could not locate the app's Assets.car"), failure)
        }
        if !FileManager.default.fileExists(atPath: backupURL(bundleID).path) {
            try? FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
            if let data = ToolBackendRegistry.shared.readFile(at: car) ?? FileManager.default.contents(atPath: car) {
                try? data.write(to: backupURL(bundleID), options: .atomic)
            }
        }
        var replaced: Int = 0, createdDark: ObjCBool = false, f2: NSString?
        // Key-preserving CoreUI re-encode of the AppIcon renditions (AssetCatalogWrapper
        // recipe): reuses each rendition's key, rebuilds its CSI from the new image,
        // compacts the car. Dark variant synthesized when the app ships none.
        guard let tempCar = FacetCarIconBuildPatched2(car, light, dark, &replaced, &createdDark, &f2) else {
            return err(L("Could not rebuild the Assets.car"), f2)
        }
        defer { try? FileManager.default.removeItem(atPath: tempCar) }
        guard let newBytes = FileManager.default.contents(atPath: tempCar) else {
            return err(L("Could not read the rebuilt Assets.car"), nil)
        }
        // The write-back (apfs chown) and cache bust are several KRW ops; hold the
        // socket carrier armed once around them so they share a single arm/park
        // (one ANE load) instead of one per op.
        krw_socket_arm_hold_begin()
        let (writeErr, writeInfo) = writeBack(newBytes, to: car)
        krw_socket_arm_hold_end()
        if let e = writeErr { return err(L("Could not write the Assets.car back"), e as NSString) }
        // Tell iconservicesagent to drop this app's rendered icon so it re-renders
        // from the changed CAR; respring alone does not invalidate the cache.
        FacetCarIconInvalidateIconCache(bundleID)
        var detail = "\(L("Replaced renditions")): \(replaced)"
        if createdDark.boolValue { detail += " · " + L("dark icon synthesized") }
        detail += " · " + writeInfo
        let persisted = writeInfo.contains("✓")
        return ToolOperationFeedback(kind: persisted ? .success : .warning,
                                     title: persisted ? L("Icon applied") : L("Written but not verified on disk"),
                                     detail: detail)
    }

    private static func targetSize(forImageAt path: String) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func applyLoose(bundleID: String, light: CGImage?, dark: CGImage?) -> ToolOperationFeedback {
        guard let cg = light ?? dark else { return err(L("No icon selected"), nil) }
        let paths = FacetCarIconLooseIconPaths(bundleID)
        guard !paths.isEmpty else {
            return err(L("Could not locate loose icon PNG files"), nil)
        }
        let fm = FileManager.default
        let backup = looseBackupDir.appendingPathComponent(bundleID, isDirectory: true)
        try? fm.createDirectory(at: backup, withIntermediateDirectories: true)
        for path in paths {
            let dest = looseBackupURL(bundleID, path)
            if !fm.fileExists(atPath: dest.path),
               let data = ToolBackendRegistry.shared.readFile(at: path) ?? fm.contents(atPath: path) {
                try? data.write(to: dest, options: .atomic)
            }
        }
        let source = UIImage(cgImage: cg)
        var replaced = 0
        var lastError: String?
        krw_socket_arm_hold_begin()
        for path in paths {
            let data: Data?
            if let size = targetSize(forImageAt: path) {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = false
                let renderer = UIGraphicsImageRenderer(size: size, format: format)
                data = renderer.pngData { _ in
                    source.draw(in: CGRect(origin: .zero, size: size))
                }
            } else {
                data = source.pngData()
            }
            guard let data else {
                lastError = "render failed"
                continue
            }
            let (err, _) = writeBack(data, to: path)
            if let err { lastError = err } else { replaced += 1 }
        }
        krw_socket_arm_hold_end()
        guard replaced > 0 else {
            return err(L("Could not write loose icon PNGs"), lastError as NSString?)
        }
        FacetCarIconInvalidateIconCache(bundleID)
        let detail = "\(L("Replaced loose PNGs")): \(replaced)/\(paths.count)"
            + (lastError.map { " · \($0)" } ?? "")
        return ToolOperationFeedback(
            kind: replaced == paths.count ? .success : .warning,
            title: replaced == paths.count ? L("Icon applied") : L("Written but not verified on disk"),
            detail: detail)
    }

    private static func restoreLoose(bundleID: String) -> ToolOperationFeedback? {
        let dir = looseBackupDir.appendingPathComponent(bundleID, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
              !files.isEmpty else { return nil }
        let paths = FacetCarIconLooseIconPaths(bundleID)
        var restored = 0
        var lastError: String?
        krw_socket_arm_hold_begin()
        for path in paths {
            let backup = dir.appendingPathComponent((path as NSString).lastPathComponent)
            guard let data = FileManager.default.contents(atPath: backup.path) else { continue }
            let (err, _) = writeBack(data, to: path)
            if let err { lastError = err } else { restored += 1 }
        }
        krw_socket_arm_hold_end()
        try? FileManager.default.removeItem(at: dir)
        FacetCarIconInvalidateIconCache(bundleID)
        clearApplied(bundleID)
        guard restored > 0 else {
            return err(L("Could not write loose icon PNGs back"), lastError as NSString?)
        }
        return ToolOperationFeedback(
            kind: .success,
            title: L("Original icon restored"),
            detail: "\(L("Restored loose PNGs")): \(restored)")
    }

    static func restore(bundleID: String) -> ToolOperationFeedback {
        if let loose = restoreLoose(bundleID: bundleID) { return loose }
        guard let data = try? Data(contentsOf: backupURL(bundleID)) else {
            return ToolOperationFeedback(kind: .warning, title: L("No backup to restore"))
        }
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else {
            return err(L("Could not locate the app's Assets.car"), failure)
        }
        krw_socket_arm_hold_begin()
        let (writeErr, writeInfo) = writeBack(data, to: car)
        krw_socket_arm_hold_end()
        if let e = writeErr { return err(L("Could not write the Assets.car back"), e as NSString) }
        FacetCarIconInvalidateIconCache(bundleID)
        clearApplied(bundleID)
        return ToolOperationFeedback(kind: .success, title: L("Original icon restored"), detail: writeInfo)
    }

    /// Writes `data` (any size) back over the root-owned car in another app's
    /// bundle. The container sandbox denies a fresh write-open on another bundle
    /// even after an apfs chown, so:
    ///   1. issue a read-write sandbox extension for this exact path (forged via
    ///      KRW, the same mechanism as activation) + apfs-chown the inode to us,
    ///      then try a real open — this is the only route that can GROW the file;
    ///   2. if that still fails (open EPERM), fall back to the FWRITE-flip writer
    ///      (writeDirectly), which sidesteps the sandbox but cannot grow a file,
    ///      so it only succeeds when the new car is <= the original size.
    /// Returns (error, info). `info` names the path taken and the verified
    /// on-disk size, surfaced in the UI so persistence can be judged without logs.
    private static func writeBack(_ data: Data, to path: String) -> (err: String?, info: String) {
        var f0: NSString?
        _ = FacetKRWIssueSandboxTokens([path], &f0)   // best-effort RW extension for this path
        var f2: NSString?
        _ = FacetKRWFileOwnPath(path, getuid(), getgid(), &f2)   // POSIX: become owner
        let fd = open(path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
        if fd >= 0 {
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var off = 0
                while off < raw.count {
                    let n = write(fd, base + off, raw.count - off)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
            fsync(fd)
            _ = fcntl(fd, F_FULLFSYNC)   // force the blocks to the device, not just UBC
            close(fd)
            if !ok { return ("write failed", "real-open") }
            return (nil, "real-open · " + diskCheck(data, at: path))
        }
        let openErr = errno
        // Middle path: FWRITE-flip descriptor + explicit ftruncate. The fresh
        // write-open above is sandbox-blocked, but flipping FWRITE on an
        // already-open read fd sidesteps the sandbox, and because we chowned the
        // inode to ourselves ftruncate now authorizes — so this can GROW another
        // app's file (which plain writeDirectly cannot).
        let (handle, _) = KRWUnlockedDescriptor.open(path)
        if let handle {
            let gfd = handle.fd
            var ok = false
            if ftruncate(gfd, off_t(data.count)) == 0 {
                lseek(gfd, 0, SEEK_SET)
                ok = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return true }
                    var off = 0
                    while off < raw.count {
                        let n = write(gfd, base + off, raw.count - off)
                        if n <= 0 { return false }
                        off += n
                    }
                    return true
                }
                fsync(gfd); _ = fcntl(gfd, F_FULLFSYNC)
            }
            handle.closeAll()
            if ok { return (nil, "ftruncate-grow · " + diskCheck(data, at: path)) }
        }
        // Last resort: writeDirectly (pads for <= original; cannot grow).
        let r = KRWSystemToolBackend.writeDirectly(data, to: path)
        let origSize = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
        if !r.ok {
            if let origSize, data.count > origSize {
                return ("open EPERM(\(openErr)); new car \(data.count)B > original \(origSize)B — cannot grow another app's file. Use a simpler/smaller icon.", "")
            }
            return ("open EPERM(\(openErr)); fallback: \(r.message)", "")
        }
        return (nil, "fileglob-fallback · " + diskCheck(data, at: path))
    }

    /// Re-reads the file bypassing the buffer cache (F_NOCACHE) and compares size
    /// + head/tail samples to what we wrote — tells us whether the bytes really
    /// hit disk (vs a buffer-cache-only write that a reboot would discard).
    private static func diskCheck(_ expected: Data, at path: String) -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return "verify?: reopen errno \(errno)" }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return "verify?: fstat errno \(errno)" }
        let sz = Int(st.st_size)
        if sz != expected.count { return "on-disk \(sz)B≠\(expected.count)B NOT-persisted" }
        let chunk = min(65536, expected.count)
        if chunk > 0 {
            var head = [UInt8](repeating: 0, count: chunk)
            lseek(fd, 0, SEEK_SET)
            let rh = read(fd, &head, chunk)
            var tail = [UInt8](repeating: 0, count: chunk)
            lseek(fd, off_t(expected.count - chunk), SEEK_SET)
            let rt = read(fd, &tail, chunk)
            let eHead = Array(expected.prefix(chunk))
            let eTail = Array(expected.suffix(chunk))
            if rh != chunk || rt != chunk || head != eHead || tail != eTail {
                return "bytes-differ NOT-persisted"
            }
        }
        return "persisted \(ByteCountFormatter.string(fromByteCount: Int64(sz), countStyle: .file)) ✓"
    }

    private static func err(_ title: String, _ detail: NSString?) -> ToolOperationFeedback {
        ToolOperationFeedback(kind: .error, title: title, detail: detail as String?)
    }
}

// MARK: - App icon thumbnail

/// Serializes + caches app-icon lookups. The private icon API talks to
/// iconservicesagent over XPC; firing it per-row concurrently is slow and
/// hammers the daemon, so loads run one at a time through this actor and the
/// result is cached.
actor CarIconLoader {
    static let shared = CarIconLoader()
    private let cache = NSCache<NSString, UIImage>()
    func icon(_ bundleID: String) -> UIImage? {
        if let c = cache.object(forKey: bundleID as NSString) { return c }
        guard let img = FacetCarIconAppIcon(bundleID) else { return nil }
        cache.setObject(img, forKey: bundleID as NSString)
        return img
    }
}

struct CarAppIcon: View {
    let bundleID: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.9))
                    .overlay(Image(systemName: "app.dashed").foregroundStyle(.secondary))
            }
        }
        .task(id: bundleID) {
            await reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .carIconApplied)) { note in
            if let bid = note.object as? String, bid == bundleID {
                Task { await reload() }
            }
        }
    }

    private func reload() async {
        if let applied = CarIconApply.loadApplied(bundleID, dark: false) {
            if !Task.isCancelled { image = applied }
            return
        }
        let img = await CarIconLoader.shared.icon(bundleID)
        if !Task.isCancelled { image = img }
    }
}

// MARK: - Icon pack import (Assets.car / real app icons)

enum CarIconPackError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

struct CarIconPackItem: Identifiable {
    let bundleID: String
    let name: String
    let image: UIImage
    let layered: Bool
    var id: String { bundleID }
}

enum CarIconPackReader {
    /// Reads `IconBundles/<bundleID>.png` entries from a SnowBoard/Anemone
    /// style pack and keeps only installed apps whose icon lives in
    /// Assets.car.
    static func read(_ url: URL, apps: [CarIconTool.CarApp])
        throws -> (items: [CarIconPackItem], ignored: Int) {
        guard !apps.isEmpty else {
            throw CarIconPackError.invalid(
                L("No installed apps with an Assets.car were found."))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw CarIconPackError.invalid(
                L("Cannot read icon pack: ") + error.localizedDescription)
        }
        let entries = Array(archive)
        var appsByID: [String: CarIconTool.CarApp] = [:]
        for app in apps {
            appsByID[app.bundleID.lowercased()] = app
        }
        let maxEntries = 4096
        let maxIconBytes = 8 * 1024 * 1024
        guard entries.count < maxEntries else {
            throw CarIconPackError.invalid(L("Icon pack has too many files."))
        }

        // Some SnowBoard/Anemone themes ship a semi-transparent rounded frame
        // overlay (for example iPhoneOverlay@3x.png). Composite it on top of
        // every matched icon before applying.
        let overlayNames: Set<String> = [
            "iphoneoverlay", "iconoverlay", "appiconoverlay", "overlay",
            "iconmask", "appiconmask", "mask",
        ]
        var overlay: UIImage?
        var overlayScale = 0
        for entry in entries {
            guard entry.type == .file else { continue }
            let path = entry.path
            guard !path.hasPrefix("__MACOSX/") else { continue }
            let file = path as NSString
            guard file.pathExtension.lowercased() == "png" else { continue }
            var stem = (file.deletingPathExtension as NSString).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = stem.lowercased()
            var scale = 1
            if lower.hasSuffix("@2x") {
                scale = 2
                stem.removeLast(3)
            } else if lower.hasSuffix("@3x") {
                scale = 3
                stem.removeLast(3)
            }
            let base = stem.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard overlayNames.contains(base), scale > overlayScale else { continue }
            guard entry.uncompressedSize > 0,
                  entry.uncompressedSize <= UInt64(maxIconBytes) else { continue }
            var data = Data()
            do {
                _ = try archive.extract(entry) { chunk in
                    guard data.count + chunk.count <= maxIconBytes else {
                        throw CarIconPackError.invalid(L("Icon is too large"))
                    }
                    data.append(chunk)
                }
                if let image = UIImage(data: data), image.cgImage != nil {
                    overlay = image
                    overlayScale = scale
                }
            } catch {
                continue
            }
        }

        var selected: [String: (item: CarIconPackItem, scale: Int)] = [:]
        var pngCount = 0
        for entry in entries {
            guard entry.type == .file else { continue }
            let path = entry.path
            guard !path.hasPrefix("__MACOSX/") else { continue }
            let file = path as NSString
            guard file.pathExtension.lowercased() == "png" else { continue }
            pngCount += 1
            var stem = (file.deletingPathExtension as NSString).lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = stem.lowercased()
            var scale = 1
            if lower.hasSuffix("@2x") {
                scale = 2
                stem.removeLast(3)
            } else if lower.hasSuffix("@3x") {
                scale = 3
                stem.removeLast(3)
            }
            stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard IconLayout.validBundleID(stem),
                  let app = appsByID[stem.lowercased()] else { continue }
            if let current = selected[app.bundleID], current.scale >= scale {
                continue
            }
            guard entry.uncompressedSize > 0,
                  entry.uncompressedSize <= UInt64(maxIconBytes) else { continue }
            var data = Data()
            do {
                _ = try archive.extract(entry) { chunk in
                    guard data.count + chunk.count <= maxIconBytes else {
                        throw CarIconPackError.invalid(
                            L("Icon is too large") + " · " + file.lastPathComponent)
                    }
                    data.append(chunk)
                }
                guard let baseImage = UIImage(data: data), baseImage.cgImage != nil else {
                    continue
                }
                let image = composited(baseImage, overlay: overlay)
                guard image.cgImage != nil else { continue }
                let name = app.name.isEmpty ? app.bundleID : app.name
                let layered = app.hasCar
                    ? CarIconApply.inspect(bundleID: app.bundleID).layered
                    : false
                selected[app.bundleID] = (
                    CarIconPackItem(bundleID: app.bundleID, name: name,
                                    image: image, layered: layered),
                    scale)
            } catch {
                continue
            }
        }
        let items = selected.values.map { $0.item }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let overlayCount = overlay == nil ? 0 : 1
        return (items, max(0, pngCount - items.count - overlayCount))
    }

    private static func composited(_ image: UIImage, overlay: UIImage?) -> UIImage {
        guard let overlay else { return image }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
            overlay.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

struct CarIconPackImportView: View {
    @Environment(\.dismiss) private var dismiss
    let ignored: Int
    let onApply: ([CarIconPackItem]) -> Void
    @State private var items: [CarIconPackItem]

    init(items: [CarIconPackItem], ignored: Int,
         onApply: @escaping ([CarIconPackItem]) -> Void) {
        _items = State(initialValue: items)
        self.ignored = ignored
        self.onApply = onApply
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(String(format: L("Matched %d apps; ignored %d icons."),
                                items.count, ignored))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    let layeredCount = items.filter { $0.layered }.count
                    if layeredCount > 0 {
                        Text(String(format: L("%d layered icons may not fully change."),
                                    layeredCount))
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        Image(uiImage: item.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                            Text(item.bundleID)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if item.layered {
                                Text(L("Layered icon; may not fully change"))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    items.remove(atOffsets: offsets)
                }
            }
            .navigationTitle(L("Import icon pack"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Apply") + " (\(items.count))") {
                        let selected = items
                        dismiss()
                        onApply(selected)
                    }
                    .disabled(items.isEmpty)
                }
            }
        }
    }
}
