import AppKit
import ArchiveCore
import Quartz
import SwiftUI

@objc(PreviewViewController)
public final class PreviewViewController: NSViewController, @preconcurrency QLPreviewingController {
    private var hostingView: NSHostingView<ArchiveQuickLookView>?

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 460))
        self.view = root
        self.preferredContentSize = NSSize(width: 640, height: 460)
    }

    public func preparePreviewOfFile(at url: URL) async throws {
        let result: (inspection: ArchiveInspection?, error: String?) = await Task.detached(priority: .userInitiated) {
            do {
                let info = try ArchivePreviewReader.inspect(url: url)
                return (info, nil)
            } catch {
                return (nil, error.localizedDescription)
            }
        }.value

        presentView(ArchiveQuickLookView(
            archiveURL: url,
            inspection: result.inspection,
            errorMessage: result.error
        ))
    }

    private func presentView(_ swiftUIView: ArchiveQuickLookView) {
        hostingView?.removeFromSuperview()
        let host = NSHostingView(rootView: swiftUIView)
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        hostingView = host
    }
}

private struct ArchiveQuickLookView: View {
    let archiveURL: URL
    let inspection: ArchiveInspection?
    let errorMessage: String?

    @State private var searchText = ""

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private var filteredEntries: [ArchiveEntry] {
        guard let entries = inspection?.entries else { return [] }
        guard !searchText.isEmpty else { return entries }
        return entries.filter { $0.path.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            contentView
        }
        .frame(minWidth: 520, minHeight: 380)
        .background(.windowBackground)
    }

    private var headerView: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: archiveURL.path))
                .resizable()
                .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 3) {
                Text(archiveURL.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let inspection {
                    HStack(spacing: 8) {
                        Text(inspection.formatName)
                        Text("•")
                        Text("\(inspection.entryCount) \(inspection.entryCount == 1 ? "item" : "items")")
                        if inspection.totalUncompressedSize > 0 {
                            Text("•")
                            Text(Self.byteFormatter.string(fromByteCount: inspection.totalUncompressedSize))
                        }
                        if inspection.isEncrypted {
                            Label("Encrypted", systemImage: "lock.fill")
                                .foregroundStyle(.orange)
                                .fontWeight(.medium)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text(archiveURL.pathExtension.uppercased())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if let inspection, !inspection.entries.isEmpty {
                TextField("Filter…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var contentView: some View {
        if let errorMessage {
            VStack(spacing: 10) {
                Image(systemName: errorMessage.lowercased().contains("encrypted") ? "lock.doc" : "exclamationmark.triangle")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.secondary)
                Text(errorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let inspection {
            if inspection.entries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: inspection.isEncrypted ? "lock.shield" : "archivebox")
                        .font(.system(size: 34, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(inspection.isEncrypted ? "Encrypted Archive" : "Empty Archive")
                        .font(.headline)
                    if inspection.isEncrypted {
                        Text("Open in Archive.app to enter password.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredEntries) { entry in
                    HStack(spacing: 8) {
                        Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                            .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                            .frame(width: 16)

                        Text(entry.path)
                            .font(.system(.body, design: .default))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        if entry.isEncrypted {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }

                        if let size = entry.size, !entry.isDirectory {
                            Text(Self.byteFormatter.string(fromByteCount: size))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    .padding(.vertical, 1)
                }
                .listStyle(.inset)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
