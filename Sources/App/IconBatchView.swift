// SPDX-License-Identifier: GPL-3.0-only
// Preview PNGs named after bundle identifiers before applying a theme.
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if canImport(ZIPFoundation)
import ZIPFoundation
#endif

struct IconImport: Identifiable {
    let id: String
    var title: String
    let png: Data

    /// Downsample while the picker URL is scoped. Keep only the rendered icon in memory.
    static func read(_ urls: [URL], titles: [String: String]) throws -> [IconImport] {
        var seen = Set<String>()
        var icons: [IconImport] = []
        for url in urls {
            try Task.checkCancellation()
            let id = url.deletingPathExtension().lastPathComponent
            guard IconLayout.validBundleID(id), seen.insert(id.lowercased()).inserted else {
                throw IconThemeError.invalidInput(L("Invalid or duplicate Bundle ID") + " · " + id)
            }
            let png = try autoreleasepool {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512,
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      CGImageSourceGetType(source) as String? == UTType.png.identifier,
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                      let data = Skins.png(from: UIImage(cgImage: cg), size: CGSize(width: 256, height: 256)) else {
                    throw IconThemeError.invalidInput(L("Cannot read PNG") + " · " + url.lastPathComponent)
                }
                return data
            }
            let title = titles[id] ?? IconThemeStore.friendlyName(for: id)
            icons.append(IconImport(id: id, title: title, png: png))
        }
        return icons
    }

    /// Downsample one PNG extracted from an icon pack.
    static func normalizedPNG(data: Data, name: String) throws -> Data {
        try autoreleasepool {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let png = Skins.png(from: UIImage(cgImage: cg), size: CGSize(width: 256, height: 256)) else {
                throw IconThemeError.invalidInput(L("Cannot read PNG") + " · " + name)
            }
            return png
        }
    }

    /// Read a SnowBoard/Anemone-style icon pack. `IconBundles/<bundleID>.png`
    /// entries are matched case-insensitively to apps currently on the Home
    /// Screen; unmatched or invalid images are ignored.
    static func readPack(_ url: URL, installed: [HomeScreenApp],
                         titles: [String: String]) throws -> (icons: [IconImport], ignored: Int) {
        guard !installed.isEmpty else {
            throw IconThemeError.invalidInput(
                L("No home-screen apps were found. Open Facet once and allow file access, then try again."))
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let archive: Archive
        do {
            archive = try Archive(url: url, accessMode: .read)
        } catch {
            throw IconThemeError.invalidInput(
                L("Cannot read icon pack: ") + error.localizedDescription)
        }
        var installedByID: [String: HomeScreenApp] = [:]
        for app in installed {
            installedByID[app.bundleID.lowercased()] = app
        }
        var selected: [String: IconImport] = [:]
        var bestScale: [String: Int] = [:]
        var pngCount = 0
        var index = 0
        let maxEntries = 4096
        let maxIconBytes = 8 * 1024 * 1024
        for entry in archive {
            defer { index += 1 }
            guard index < maxEntries else {
                throw IconThemeError.invalidInput(L("Icon pack has too many files."))
            }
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
                  let app = installedByID[stem.lowercased()] else { continue }
            if let current = bestScale[app.bundleID], current >= scale { continue }
            guard entry.uncompressedSize > 0,
                  entry.uncompressedSize <= UInt64(maxIconBytes) else { continue }
            var data = Data()
            do {
                _ = try archive.extract(entry) { chunk in
                    guard data.count + chunk.count <= maxIconBytes else {
                        throw IconThemeError.invalidInput(
                            L("Icon is too large") + " · " + file.lastPathComponent)
                    }
                    data.append(chunk)
                }
                let png = try IconImport.normalizedPNG(data: data, name: file.lastPathComponent)
                let title = titles[app.bundleID] ?? app.displayName
                selected[app.bundleID] = IconImport(id: app.bundleID, title: title, png: png)
                bestScale[app.bundleID] = scale
            } catch {
                continue
            }
        }
        let icons = selected.values.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        return (icons, max(0, pngCount - icons.count))
    }
}

struct IconBatchView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: IconThemeModel
    @State private var picking = false
    @State private var pickingPack = false
    @State private var reading = false
    @State private var icons: [IconImport] = []
    @State private var hideOriginal = true
    @State private var failure: String?
    @State private var packSummary = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(L("Import icon pack (.zip)")) {
                        pickingPack = true
                    }
                    .disabled(reading)
                    Button(L("Select PNG files")) {
                        picking = true
                    }
                    .disabled(reading)
                    if reading {
                        ProgressView()
                    }
                    Toggle(L("Auto-hide original app & replace in place"), isOn: $hideOriginal)
                } footer: {
                    Text(L("Import an icon pack (.zip) containing IconBundles/<Bundle ID>.png, or select PNG files named by Bundle ID. Only apps on the Home Screen are matched."))
                }
                if !packSummary.isEmpty {
                    Text(packSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let failure {
                    Text(failure).foregroundStyle(.red)
                }
                ForEach($icons) { $icon in
                    HStack {
                        IconThumb(data: icon.png)
                        VStack(alignment: .leading) {
                            TextField(L("Title"), text: $icon.title)
                            Text(icon.id).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    icons.remove(atOffsets: offsets)
                }
            }
            .navigationTitle(L("Import icon theme"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Cancel")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Apply") + " (\(icons.count))") {
                        let selected = icons
                        let hide = hideOriginal
                        dismiss()
                        Task {
                            await model.applyBatch(selected, hideOriginal: hide)
                        }
                    }
                    .disabled(reading || model.busy || icons.isEmpty || icons.contains {
                        $0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    })
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.png], allowsMultipleSelection: true) { result in
                reading = true
                icons = []
                failure = nil
                packSummary = ""
                var titles: [String: String] = [:]
                for record in model.records {
                    titles[record.bundleID] = record.title
                }
                let existing = titles
                Task {
                    defer { reading = false }
                    do {
                        let urls = try result.get()
                        icons = try await Task.detached(priority: .userInitiated) {
                            try IconImport.read(urls, titles: existing)
                        }.value
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            .fileImporter(isPresented: $pickingPack, allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
                reading = true
                icons = []
                failure = nil
                packSummary = ""
                let installed = model.homeApps
                var titles: [String: String] = [:]
                for record in model.records {
                    titles[record.bundleID] = record.title
                }
                let existing = titles
                Task {
                    defer { reading = false }
                    do {
                        let urls = try result.get()
                        guard let url = urls.first else { return }
                        let outcome = try await Task.detached(priority: .userInitiated) {
                            try IconImport.readPack(url, installed: installed, titles: existing)
                        }.value
                        icons = outcome.icons
                        packSummary = String(format: L("Matched %d home-screen apps; ignored %d icons"), outcome.icons.count, outcome.ignored)
                        if icons.isEmpty {
                            failure = L("No matching home-screen apps were found in this icon pack.")
                        }
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            .task {
                if model.homeApps.isEmpty {
                    await model.refreshApps()
                }
            }
        }
    }
}
