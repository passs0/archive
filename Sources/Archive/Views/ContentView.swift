import ArchiveCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

public struct ContentView: View {
    @Bindable var viewModel: ArchiveViewModel
    @State private var isDropTargeted = false
    @State private var showPassword = false

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    public init(viewModel: ArchiveViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            if viewModel.isQuickExtractMode {
                quickStatusBarView
            } else {
                mainWorkspaceView
            }
        }
        .sheet(item: $viewModel.passwordPromptRequest) { request in
            PasswordPromptSheet(
                request: request,
                defaultRememberInKeychain: viewModel.rememberPasswordInKeychain
            ) { enteredPassword, remember in
                viewModel.passwordPromptRequest = nil
                viewModel.rememberPasswordInKeychain = remember
                switch request.purpose {
                case .extract:
                    viewModel.performDecompression(passwordOverride: enteredPassword, saveToKeychain: remember)
                case .verify:
                    viewModel.verifySelectedArchive(passwordOverride: enteredPassword, saveToKeychain: remember)
                case .inspect:
                    if remember {
                        KeychainPasswordStore.savePassword(enteredPassword, for: request.archiveURL)
                        viewModel.refreshSavedPasswords()
                    }
                    viewModel.inspectArchive(request.archiveURL, password: enteredPassword, openContentsOnFinish: true)
                }
            } onCancel: {
                viewModel.passwordPromptRequest = nil
                if viewModel.isQuickExtractMode {
                    viewModel.dismissQuickStatus()
                }
            }
        }
        .sheet(isPresented: $viewModel.shouldShowContentsSheet) {
            if let inspection = viewModel.inspection {
                ArchiveContentsSheet(
                    archiveName: viewModel.selectedItems.first?.lastPathComponent ?? "Archive",
                    inspection: inspection
                ) { selectedPaths in
                    viewModel.shouldShowContentsSheet = false
                    viewModel.performDecompression(selectedEntryPaths: selectedPaths)
                }
            }
        }
    }

    private var mainWorkspaceView: some View {
        VStack(spacing: 14) {
            if viewModel.tools.unar == nil && viewModel.mode == .decompress {
                missingToolsBanner
            }
            dropZone
            if !viewModel.selectedItems.isEmpty {
                optionsCard
                statusFooter
            } else if viewModel.statusMessage != nil || viewModel.errorMessage != nil {
                statusFooter
            }
        }
        .padding(14)
        .frame(width: 520)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $viewModel.mode) {
                    ForEach(OperationMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    viewModel.openFilePanel()
                } label: {
                    Label("Add Files", systemImage: "plus")
                }
                .help("Open files or archives (⌘O)")
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
    }

    private var quickStatusBarView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let first = viewModel.selectedItems.first {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: first.path))
                        .resizable()
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "zipper.page")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.statusMessage ?? "Extracting…")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let error = viewModel.errorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }

                Spacer()

                if viewModel.isProcessing, let progress = viewModel.progress {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if viewModel.isProcessing {
                    Button("Cancel", role: .cancel) {
                        viewModel.cancelCurrentOperation()
                    }
                    .controlSize(.small)
                } else if viewModel.errorMessage != nil {
                    Button("Done") {
                        viewModel.dismissQuickStatus()
                    }
                    .controlSize(.small)
                }
            }

            if viewModel.isProcessing {
                if let progress = viewModel.progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    // MARK: - Tool Verification Banner

    private var missingToolsBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Encrypted RAR and split volumes need unar")
                    .font(.caption.weight(.semibold))
                Text("Everything else extracts without it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if viewModel.isInstallingEngine {
                ProgressView()
                    .controlSize(.small)
            } else {
                Button("Download Engine") {
                    viewModel.installUnarEngine()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Verify") {
                    viewModel.refreshTools()
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Drop Zone

    private var dropZone: some View {
        Group {
            if viewModel.selectedItems.isEmpty {
                emptyDropState
            } else {
                selectedItemsCard
            }
        }
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.08) : Color(nsColor: .controlBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color(nsColor: .separatorColor),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: viewModel.selectedItems.isEmpty ? [6, 4] : [])
                )
        )
        .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
    }

    private var emptyDropState: some View {
        VStack(spacing: 12) {
            Image(systemName: viewModel.mode == .compress ? "zipper.page" : "shippingbox.and.arrow.backward")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                .frame(width: 48, height: 48)

            VStack(spacing: 4) {
                Text(viewModel.mode == .compress ? "Drop Files or Folders to Compress" : "Drop Archives to Extract")
                    .font(.headline)
                    .lineLimit(1)
                Text("Supports ZIP, 7Z, RAR, TAR, GZ, XZ, ZST, ISO, DMG, EXE, and more")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
            }

            Button("Choose Files…") {
                viewModel.openFilePanel()
            }
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 180)
    }

    private var selectedItemsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(selectionSummaryTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if viewModel.mode == .decompress, let inspection = viewModel.inspection, !inspection.entries.isEmpty {
                    Button {
                        viewModel.shouldShowContentsSheet = true
                    } label: {
                        Label("Contents", systemImage: "list.bullet.indent")
                            .font(.caption)
                    }
                    .buttonStyle(.link)
                }

                Button("Clear") {
                    viewModel.clearSelection()
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(viewModel.isProcessing)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(viewModel.selectedItems, id: \.self) { url in
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                .resizable()
                                .frame(width: 20, height: 20)

                            Text(url.lastPathComponent)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            if let sizeText = formattedItemSize(url) {
                                Text(sizeText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .frame(maxHeight: 130)

            if viewModel.mode == .decompress {
                archiveMetadataBar
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var archiveMetadataBar: some View {
        if viewModel.isInspecting {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Inspecting archive…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let info = viewModel.inspection {
            HStack(spacing: 8) {
                Label(info.formatName, systemImage: "doc.zipper")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if info.entryCount > 0 {
                    Text("• \(info.entryCount) items")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if info.totalUncompressedSize > 0 {
                    Text("• \(Self.byteFormatter.string(fromByteCount: info.totalUncompressedSize))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if info.isEncrypted {
                    Label("Encrypted", systemImage: "lock.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    // MARK: - Options Card

    private var optionsCard: some View {
        GroupBox {
            Group {
                if viewModel.mode == .compress {
                    compressOptionsView
                } else {
                    decompressOptionsView
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var compressOptionsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Format")
                    .frame(width: 90, alignment: .leading)
                Picker("Format", selection: $viewModel.compressFormat) {
                    ForEach(CompressionFormat.allCases) { fmt in
                        let supported = viewModel.tools.isCompressionSupported(for: fmt)
                        Text(supported ? "\(fmt.rawValue) — \(fmt.subtitle)" : "\(fmt.rawValue) (CLI missing)")
                            .tag(fmt)
                    }
                }
                .labelsHidden()
            }

            if let missingNote = viewModel.tools.missingRequirementNote(for: viewModel.compressFormat) {
                Label(missingNote, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if viewModel.compressFormat.supportsCompressionLevel {
                HStack {
                    Text("Level")
                        .frame(width: 90, alignment: .leading)
                    Picker("Level", selection: $viewModel.compressionLevel) {
                        ForEach(CompressionLevel.allCases) { level in
                            Text(level.rawValue).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            if viewModel.compressFormat.supportsSplitVolumes {
                HStack {
                    Text("Split")
                        .frame(width: 90, alignment: .leading)
                    Picker("Split", selection: $viewModel.splitVolumePreset) {
                        ForEach(SplitVolumePreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }
                    .labelsHidden()

                    if viewModel.splitVolumePreset == .custom {
                        TextField("MB", value: $viewModel.customSplitMB, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                            .multilineTextAlignment(.trailing)
                        Text("MB")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if viewModel.compressFormat.supportsPassword {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Toggle("Encrypt with password", isOn: $viewModel.usePassword)
                        Spacer()
                        if viewModel.usePassword {
                            Text(encryptionBadgeText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if viewModel.usePassword {
                        HStack {
                            Group {
                                if showPassword {
                                    TextField("Password", text: $viewModel.password)
                                } else {
                                    SecureField("Password", text: $viewModel.password)
                                }
                            }
                            .textFieldStyle(.roundedBorder)

                            Button {
                                showPassword.toggle()
                            } label: {
                                Image(systemName: showPassword ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.borderless)
                            .help(showPassword ? "Hide password" : "Show password")
                        }

                        Toggle("Save password in Keychain", isOn: $viewModel.rememberPasswordInKeychain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if viewModel.compressFormat.supportsRecoveryRecord {
                Toggle("Add 5% recovery record (RAR repair protection)", isOn: $viewModel.includeRecoveryRecord)
                    .font(.subheadline)
            }

            Toggle("Exclude macOS metadata (.DS_Store, resource forks)", isOn: $viewModel.excludeMacMetadata)
                .font(.subheadline)
        }
        .padding(4)
    }

    private var decompressOptionsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Destination")
                    .frame(width: 90, alignment: .leading)

                if let custom = viewModel.customDestinationURL {
                    Text(custom.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Same Folder") {
                        viewModel.customDestinationURL = nil
                    }
                    .controlSize(.small)
                } else {
                    Text("Same Folder as Archive")
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                Button("Choose…") {
                    viewModel.chooseDestinationFolder()
                }
                .controlSize(.small)
            }

            HStack {
                Text("If File Exists")
                    .frame(width: 90, alignment: .leading)
                Picker("If File Exists", selection: $viewModel.conflictPolicy) {
                    ForEach(ConflictPolicy.allCases) { policy in
                        Text(policy.rawValue).tag(policy)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            HStack {
                Text("Password")
                    .frame(width: 90, alignment: .leading)
                SecureField("Optional (prompted automatically if needed)", text: $viewModel.password)
                    .textFieldStyle(.roundedBorder)
            }
        }
        .padding(4)
    }

    // MARK: - Footer

    private var statusFooter: some View {
        VStack(spacing: 10) {
            if let error = viewModel.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(8)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            } else if let status = viewModel.statusMessage {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if viewModel.isProcessing {
                            if viewModel.progress == nil {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        } else if viewModel.lastOutputURL != nil || viewModel.verificationResult?.isValid == true {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if viewModel.isProcessing, let progress = viewModel.progress {
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if let outputURL = viewModel.lastOutputURL, !viewModel.isProcessing {
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([outputURL])
                            }
                            .controlSize(.small)
                        }
                    }

                    if viewModel.isProcessing, let progress = viewModel.progress {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                    }
                }
            }

            HStack {
                if viewModel.canVerifySelectedArchive && !viewModel.isProcessing {
                    Button("Verify Integrity") {
                        viewModel.verifySelectedArchive()
                    }
                    .help("Verify archive checksums and split volumes without extracting")
                }
                if viewModel.canRepairSelectedArchive && !viewModel.isProcessing {
                    Button("Repair Archive…") {
                        viewModel.repairSelectedArchive()
                    }
                    .help("Rebuild damaged ZIP headers or salvage intact files into a clean archive")
                }
                Spacer()
                if viewModel.isProcessing {
                    Button("Cancel", role: .cancel) {
                        viewModel.cancelCurrentOperation()
                    }
                } else {
                    Button(viewModel.mode == .compress ? "Compress…" : "Extract") {
                        viewModel.performPrimaryAction()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canRunPrimaryAction)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
    }

    private var encryptionBadgeText: String {
        switch viewModel.compressFormat {
        case .zip:
            return viewModel.tools.usesAES256ForZip ? "AES-256" : "ZipCrypto"
        case .sevenZ, .dmg:
            return "AES-256"
        default:
            return ""
        }
    }

    private var canRunPrimaryAction: Bool {
        guard !viewModel.selectedItems.isEmpty, !viewModel.isProcessing else { return false }
        if viewModel.mode == .compress {
            guard viewModel.tools.isCompressionSupported(for: viewModel.compressFormat) else { return false }
            if viewModel.usePassword && viewModel.password.isEmpty { return false }
        }
        return true
    }

    private var selectionSummaryTitle: String {
        let count = viewModel.selectedItems.count
        return count == 1 ? "1 item selected" : "\(count) items selected"
    }

    private func formattedItemSize(_ url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]),
              values.isDirectory != true,
              let size = values.fileSize else {
            return nil
        }
        return Self.byteFormatter.string(fromByteCount: Int64(size))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        Task { @MainActor in
            var droppedURLs: [URL] = []
            for provider in fileProviders {
                if let url = await loadFileURL(from: provider) {
                    droppedURLs.append(url)
                }
            }
            if !droppedURLs.isEmpty {
                viewModel.handleIncomingURLs(droppedURLs)
            }
        }
        return true
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private struct PasswordPromptSheet: View {
    let request: PasswordPromptRequest
    let defaultRememberInKeychain: Bool
    let onSubmit: (String, Bool) -> Void
    let onCancel: () -> Void

    @State private var enteredPassword = ""
    @State private var rememberInKeychain: Bool

    init(
        request: PasswordPromptRequest,
        defaultRememberInKeychain: Bool,
        onSubmit: @escaping (String, Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.defaultRememberInKeychain = defaultRememberInKeychain
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self._rememberInKeychain = State(initialValue: defaultRememberInKeychain)
    }

    private var actionTitle: String {
        switch request.purpose {
        case .extract: return "Extract"
        case .verify: return "Verify"
        case .inspect: return "Unlock"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Password Required")
                        .font(.headline)
                    Text(request.archiveURL.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if request.isRetry {
                Text("Incorrect password. Please try again.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            SecureField("Enter archive password", text: $enteredPassword)
                .textFieldStyle(.roundedBorder)

            Toggle("Remember password in Keychain", isOn: $rememberInKeychain)
                .font(.caption)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                Button(actionTitle) {
                    onSubmit(enteredPassword, rememberInKeychain)
                }
                .buttonStyle(.borderedProminent)
                .disabled(enteredPassword.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

private struct ArchiveContentsSheet: View {
    let archiveName: String
    let inspection: ArchiveInspection
    let onExtractSelected: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedPaths: Set<String> = []
    @State private var searchText = ""

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private var filteredEntries: [ArchiveEntry] {
        guard !searchText.isEmpty else { return inspection.entries }
        return inspection.entries.filter {
            $0.path.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(archiveName)
                        .font(.headline)
                    Text("\(inspection.formatName) • \(inspection.entryCount) entries")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Select All") {
                    selectedPaths = Set(filteredEntries.map(\.path))
                }
                .controlSize(.small)
                Button("None") {
                    selectedPaths.removeAll()
                }
                .controlSize(.small)
                .disabled(selectedPaths.isEmpty)
            }

            TextField("Filter files…", text: $searchText)
                .textFieldStyle(.roundedBorder)

            List(filteredEntries) { entry in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(
                        get: { selectedPaths.contains(entry.path) },
                        set: { isOn in
                            if isOn { selectedPaths.insert(entry.path) }
                            else { selectedPaths.remove(entry.path) }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.checkbox)

                    Image(systemName: entry.isDirectory ? "folder" : "doc")
                        .foregroundStyle(.secondary)
                    Text(entry.path)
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
            }
            .listStyle(.inset)

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                Button(selectedPaths.isEmpty ? "Extract Selected" : "Extract Selected (\(selectedPaths.count))") {
                    onExtractSelected(Array(selectedPaths))
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedPaths.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 420)
    }
}
