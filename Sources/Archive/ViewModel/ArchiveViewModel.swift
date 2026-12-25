import ArchiveCore
import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

public enum OperationMode: String, CaseIterable, Identifiable, Sendable {
    case compress = "Compress"
    case decompress = "Decompress"

    public var id: String { rawValue }
}

public enum IncomingAction: Sendable {
    case standard
    case quickExtract
    case selectiveExtract
}

public enum PasswordPromptPurpose: Sendable {
    case extract
    case verify
    case inspect
}

public struct PasswordPromptRequest: Identifiable, Sendable {
    public let id = UUID()
    public let archiveURL: URL
    public let isRetry: Bool
    public let purpose: PasswordPromptPurpose

    public init(archiveURL: URL, isRetry: Bool, purpose: PasswordPromptPurpose = .extract) {
        self.archiveURL = archiveURL
        self.isRetry = isRetry
        self.purpose = purpose
    }
}

@Observable
@MainActor
public final class ArchiveViewModel {
    public var mode: OperationMode = .compress
    public var selectedItems: [URL] = []
    public var inspection: ArchiveInspection?
    public var isInspecting = false

    // Compression options
    public var compressFormat: CompressionFormat {
        didSet { UserDefaults.standard.set(compressFormat.rawValue, forKey: "defaultCompressFormat") }
    }
    public var compressionLevel: CompressionLevel {
        didSet { UserDefaults.standard.set(compressionLevel.rawValue, forKey: "defaultCompressionLevel") }
    }
    public var usePassword = false
    public var password = ""
    public var splitVolumePreset: SplitVolumePreset = .none
    public var customSplitMB: Int = 25
    public var includeRecoveryRecord = true
    public var excludeMacMetadata: Bool {
        didSet { UserDefaults.standard.set(excludeMacMetadata, forKey: "excludeMacMetadata") }
    }

    // Keychain password memory
    public var rememberPasswordInKeychain: Bool {
        didSet { UserDefaults.standard.set(rememberPasswordInKeychain, forKey: "rememberPasswordInKeychain") }
    }
    public var autoFillKeychainPasswords: Bool {
        didSet { UserDefaults.standard.set(autoFillKeychainPasswords, forKey: "autoFillKeychainPasswords") }
    }
    public var savedKeychainPasswords: [SavedArchivePassword] = []

    // Decompression options
    public var conflictPolicy: ConflictPolicy {
        didSet { UserDefaults.standard.set(conflictPolicy.rawValue, forKey: "conflictPolicy") }
    }
    public var createSubfolderWhenMultiple: Bool {
        didSet { UserDefaults.standard.set(createSubfolderWhenMultiple, forKey: "createSubfolderWhenMultiple") }
    }
    public var customDestinationURL: URL?

    // Shared preferences
    public var revealInFinder: Bool {
        didSet { UserDefaults.standard.set(revealInFinder, forKey: "revealInFinder") }
    }

    // Execution state
    public var isProcessing = false
    public var isInstallingEngine = false
    public var isQuickExtractMode = false
    public var terminateAfterQuickAction = false
    public var shouldShowContentsSheet = false
    public var progress: Double?
    public var statusMessage: String?
    public var errorMessage: String?
    public var lastOutputURL: URL?
    public var verificationResult: ArchiveVerificationResult?
    public var passwordPromptRequest: PasswordPromptRequest?

    public private(set) var tools: ToolInventory
    private var engine: ArchiveEngine
    private var currentTask: Task<Void, Never>?

    public init(tools: ToolInventory = ToolLocator.discover()) {
        self.tools = tools
        self.engine = ArchiveEngine(tools: tools)

        let defaults = UserDefaults.standard
        if let rawFmt = defaults.string(forKey: "defaultCompressFormat"),
           let fmt = CompressionFormat(rawValue: rawFmt) {
            self.compressFormat = fmt
        } else {
            self.compressFormat = .zip
        }

        if let rawLvl = defaults.string(forKey: "defaultCompressionLevel"),
           let lvl = CompressionLevel(rawValue: rawLvl) {
            self.compressionLevel = lvl
        } else {
            self.compressionLevel = .normal
        }

        self.excludeMacMetadata = defaults.object(forKey: "excludeMacMetadata") as? Bool ?? true

        if let rawPol = defaults.string(forKey: "conflictPolicy"),
           let pol = ConflictPolicy(rawValue: rawPol) {
            self.conflictPolicy = pol
        } else {
            self.conflictPolicy = .rename
        }

        self.createSubfolderWhenMultiple = defaults.object(forKey: "createSubfolderWhenMultiple") as? Bool ?? true
        self.revealInFinder = defaults.object(forKey: "revealInFinder") as? Bool ?? true
        self.rememberPasswordInKeychain = defaults.object(forKey: "rememberPasswordInKeychain") as? Bool ?? true
        self.autoFillKeychainPasswords = defaults.object(forKey: "autoFillKeychainPasswords") as? Bool ?? true
        self.savedKeychainPasswords = KeychainPasswordStore.listSavedEntries()
    }

    public var effectiveSplitVolumeMB: Int? {
        guard compressFormat.supportsSplitVolumes else { return nil }
        if splitVolumePreset == .custom {
            return max(1, customSplitMB)
        }
        return splitVolumePreset.megabytes
    }

    public func refreshSavedPasswords() {
        savedKeychainPasswords = KeychainPasswordStore.listSavedEntries()
    }

    public func deleteSavedPassword(_ entry: SavedArchivePassword) {
        KeychainPasswordStore.deletePassword(forAccount: entry.account)
        refreshSavedPasswords()
    }

    public func clearSavedPasswords() {
        KeychainPasswordStore.clearAll()
        refreshSavedPasswords()
    }

    /// Finder "open" events: archives extract immediately (like Archive Utility); anything else is staged for compression.
    public func handleFinderOpen(_ urls: [URL], launchedForThisOnly: Bool) {
        let valid = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !valid.isEmpty else { return }
        if valid.allSatisfy({ ArchiveFileDetector.isArchive($0) }) {
            performQuickExtraction(urls: valid, terminateWhenDone: launchedForThisOnly)
        } else {
            handleIncomingURLs(valid)
        }
    }

    public func handleIncomingURLs(
        _ urls: [URL],
        forcedMode: OperationMode? = nil,
        action: IncomingAction = .standard
    ) {
        let valid = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !valid.isEmpty else { return }

        errorMessage = nil
        statusMessage = nil
        lastOutputURL = nil
        verificationResult = nil
        progress = nil
        shouldShowContentsSheet = false
        isQuickExtractMode = (action == .quickExtract)

        let allArchives = valid.allSatisfy { ArchiveFileDetector.isArchive($0) }
        let resolvedMode = forcedMode ?? (allArchives ? .decompress : .compress)
        mode = resolvedMode

        if resolvedMode == .decompress {
            let primary = ArchiveFileDetector.primaryVolumes(from: valid)
            selectedItems = primary
            if action == .quickExtract {
                if primary.count == 1 {
                    inspectArchive(primary[0])
                } else {
                    inspection = nil
                }
                performDecompression()
            } else if primary.count == 1 {
                inspectArchive(primary[0], openContentsOnFinish: action == .selectiveExtract)
            } else {
                inspection = nil
            }
        } else {
            selectedItems = valid
            inspection = nil
        }
    }

    public func refreshTools() {
        let updated = ToolLocator.discover()
        tools = updated
        engine = ArchiveEngine(tools: updated)
    }

    public func installUnarEngine() {
        guard !isInstallingEngine else { return }
        isInstallingEngine = true
        errorMessage = nil
        statusMessage = "Downloading unar engine…"

        Task {
            do {
                _ = try await EngineInstaller.downloadAndInstallUnar()
                self.refreshTools()
                self.isInstallingEngine = false
                self.statusMessage = "Installed unar & lsar to Application Support."
            } catch {
                self.isInstallingEngine = false
                self.statusMessage = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func clearSelection() {
        selectedItems = []
        inspection = nil
        errorMessage = nil
        statusMessage = nil
        lastOutputURL = nil
        verificationResult = nil
        password = ""
        usePassword = false
        isQuickExtractMode = false
        shouldShowContentsSheet = false
    }

    public func openFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Select files or folders to compress, or an archive to extract."
        if panel.runModal() == .OK {
            handleIncomingURLs(panel.urls)
        }
    }

    public func chooseDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose destination folder for extracted files."
        if panel.runModal() == .OK, let url = panel.url {
            customDestinationURL = url
        }
    }

    public func cancelCurrentOperation() {
        currentTask?.cancel()
        currentTask = nil
        isProcessing = false
        progress = nil
        statusMessage = "Cancelled."
        if isQuickExtractMode {
            dismissQuickStatus()
        }
    }

    /// Closes the compact progress view; quits when the app was launched only for a Finder action.
    public func dismissQuickStatus() {
        isQuickExtractMode = false
        if terminateAfterQuickAction {
            NSApp.terminate(nil)
        }
    }

    public func inspectArchive(
        _ url: URL,
        password: String? = nil,
        openContentsOnFinish: Bool = false
    ) {
        isInspecting = true
        let resolvedPassword = password
            ?? (self.password.isEmpty ? nil : self.password)
            ?? (autoFillKeychainPasswords ? KeychainPasswordStore.password(for: url) : nil)
        Task {
            do {
                let info = try await engine.inspect(archiveURL: url, password: resolvedPassword)
                self.inspection = info
                if openContentsOnFinish && !info.entries.isEmpty {
                    self.shouldShowContentsSheet = true
                }
            } catch ArchiveError.passwordRequired, ArchiveError.wrongPassword {
                self.inspection = ArchiveInspection(
                    formatName: url.pathExtension.uppercased(),
                    isEncrypted: true,
                    entryCount: 0,
                    totalUncompressedSize: 0,
                    entries: []
                )
                if openContentsOnFinish {
                    self.passwordPromptRequest = PasswordPromptRequest(archiveURL: url, isRetry: false, purpose: .inspect)
                }
            } catch {
                self.inspection = nil
                if openContentsOnFinish {
                    self.errorMessage = error.localizedDescription
                }
            }
            self.isInspecting = false
        }
    }

    public var canVerifySelectedArchive: Bool {
        mode == .decompress
            && selectedItems.count == 1
            && ArchiveFileDetector.isArchive(selectedItems[0])
            && !isProcessing
    }

    public func verifySelectedArchive(
        passwordOverride: String? = nil,
        saveToKeychain: Bool? = nil
    ) {
        guard canVerifySelectedArchive else { return }
        let sourceURL = selectedItems[0]

        let explicitPassword = passwordOverride ?? (password.isEmpty ? nil : password)
        let keychainPassword = (explicitPassword == nil && autoFillKeychainPasswords)
            ? KeychainPasswordStore.password(for: sourceURL)
            : nil
        let activePassword = explicitPassword ?? keychainPassword

        isProcessing = true
        progress = nil
        errorMessage = nil
        verificationResult = nil
        statusMessage = "Verifying \(sourceURL.lastPathComponent)…"

        currentTask = Task {
            do {
                let result = try await engine.verifyIntegrity(archiveURL: sourceURL, password: activePassword)
                if result.isValid,
                   let usedPassword = passwordOverride,
                   !usedPassword.isEmpty,
                   (saveToKeychain ?? rememberPasswordInKeychain) {
                    KeychainPasswordStore.savePassword(usedPassword, for: sourceURL)
                    self.refreshSavedPasswords()
                }
                self.isProcessing = false
                self.verificationResult = result
                if result.isValid {
                    self.statusMessage = result.details
                } else {
                    self.statusMessage = nil
                    self.errorMessage = result.details
                }
            } catch ArchiveError.passwordRequired {
                self.isProcessing = false
                self.statusMessage = nil
                self.passwordPromptRequest = PasswordPromptRequest(archiveURL: sourceURL, isRetry: false, purpose: .verify)
            } catch ArchiveError.wrongPassword {
                self.isProcessing = false
                self.statusMessage = nil
                let usedManual = (explicitPassword != nil)
                self.passwordPromptRequest = PasswordPromptRequest(archiveURL: sourceURL, isRetry: usedManual, purpose: .verify)
            } catch is CancellationError, ArchiveError.cancelled {
                self.isProcessing = false
                self.statusMessage = "Verification cancelled."
            } catch {
                self.isProcessing = false
                self.errorMessage = error.localizedDescription
                self.statusMessage = nil
            }
        }
    }

    public var canRepairSelectedArchive: Bool {
        mode == .decompress
            && selectedItems.count == 1
            && ArchiveFileDetector.isArchive(selectedItems[0])
            && !isProcessing
    }

    public func repairSelectedArchive() {
        guard canRepairSelectedArchive else { return }
        let sourceURL = selectedItems[0]

        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        let baseName = ArchiveFileDetector.strippedArchiveName(for: sourceURL)
        let isZip = sourceURL.pathExtension.lowercased() == "zip"
        savePanel.nameFieldStringValue = "\(baseName)-repaired.zip"
        savePanel.directoryURL = sourceURL.deletingLastPathComponent()
        savePanel.message = isZip
            ? "Save the repaired ZIP archive."
            : "Salvage intact files into a clean repaired archive."

        guard savePanel.runModal() == .OK, let outputURL = savePanel.url else {
            return
        }

        let activePassword = password.isEmpty ? nil : password
        isProcessing = true
        errorMessage = nil
        lastOutputURL = nil
        statusMessage = "Repairing \(sourceURL.lastPathComponent)…"

        currentTask = Task {
            do {
                let resultURL = try await engine.repairArchive(
                    archiveURL: sourceURL,
                    outputURL: outputURL,
                    password: activePassword
                )
                self.isProcessing = false
                self.lastOutputURL = resultURL
                self.statusMessage = "Repaired → \(resultURL.lastPathComponent)"
                if self.revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([resultURL])
                }
            } catch is CancellationError, ArchiveError.cancelled {
                self.isProcessing = false
                self.statusMessage = "Repair cancelled."
            } catch {
                self.isProcessing = false
                self.errorMessage = error.localizedDescription
                self.statusMessage = nil
            }
        }
    }

    public func performQuickCompression(urls: [URL], terminateWhenDone: Bool) {
        let valid = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !valid.isEmpty else { return }

        selectedItems = valid
        mode = .compress
        isQuickExtractMode = true
        terminateAfterQuickAction = terminateWhenDone
        errorMessage = nil
        lastOutputURL = nil

        let format = compressFormat
        let baseName: String
        if valid.count == 1 {
            let item = valid[0]
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            baseName = isDir ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
        } else {
            baseName = "Archive"
        }

        let parentDir = valid[0].deletingLastPathComponent()
        var outputURL = parentDir.appendingPathComponent("\(baseName).\(format.fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: outputURL.path) {
            outputURL = parentDir.appendingPathComponent("\(baseName) \(counter).\(format.fileExtension)")
            counter += 1
        }

        let options = CompressOptions(
            format: format,
            level: compressionLevel,
            password: nil,
            splitVolumeMB: effectiveSplitVolumeMB,
            recoveryRecordPercent: (format.supportsRecoveryRecord && includeRecoveryRecord) ? 5 : nil,
            excludeMacMetadata: excludeMacMetadata,
            deleteSourceAfterCompression: false
        )

        isProcessing = true
        progress = nil
        statusMessage = "Compressing \(valid.count == 1 ? valid[0].lastPathComponent : "\(valid.count) items")…"

        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resultURL = try await engine.compress(
                    inputs: valid,
                    outputURL: outputURL,
                    options: options
                ) { fraction in
                    Task { @MainActor [self] in
                        self.progress = fraction
                    }
                }
                self.isProcessing = false
                self.progress = 1.0
                self.lastOutputURL = resultURL
                self.statusMessage = "Done — \(resultURL.lastPathComponent)"
                if self.revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([resultURL])
                }
                await self.finishQuickActionIfNeeded()
            } catch is CancellationError, ArchiveError.cancelled {
                self.isProcessing = false
                self.progress = nil
                self.statusMessage = "Cancelled."
                await self.finishQuickActionIfNeeded()
            } catch {
                self.isProcessing = false
                self.progress = nil
                self.errorMessage = error.localizedDescription
                self.statusMessage = nil
            }
        }
    }

    public func performQuickExtraction(urls: [URL], terminateWhenDone: Bool) {
        terminateAfterQuickAction = terminateWhenDone
        handleIncomingURLs(urls, forcedMode: .decompress, action: .quickExtract)
    }

    private func finishQuickActionIfNeeded() async {
        guard isQuickExtractMode else { return }
        try? await Task.sleep(for: .milliseconds(700))
        guard isQuickExtractMode && errorMessage == nil else { return }
        if terminateAfterQuickAction {
            NSApp.terminate(nil)
        } else {
            isQuickExtractMode = false
            progress = nil
        }
    }

    public func performPrimaryAction() {
        switch mode {
        case .compress:
            performCompression()
        case .decompress:
            performDecompression()
        }
    }

    public func performCompression() {
        guard !selectedItems.isEmpty, !isProcessing else { return }

        if usePassword && !compressFormat.supportsPassword {
            errorMessage = ArchiveError.unsupportedPasswordFormat(compressFormat).localizedDescription
            return
        }

        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.nameFieldStringValue = suggestedArchiveFilename()
        if let firstParent = selectedItems.first?.deletingLastPathComponent() {
            savePanel.directoryURL = firstParent
        }
        savePanel.message = "Choose where to save the \(compressFormat.rawValue) archive."

        guard savePanel.runModal() == .OK, var outputURL = savePanel.url else {
            return
        }

        let expectedExt = compressFormat.fileExtension
        if !outputURL.lastPathComponent.lowercased().hasSuffix(".\(expectedExt)") {
            outputURL = outputURL.appendingPathExtension(expectedExt)
        }

        let items = selectedItems
        let activePassword = (usePassword && !password.isEmpty) ? password : nil
        let shouldSavePassword = rememberPasswordInKeychain
        let options = CompressOptions(
            format: compressFormat,
            level: compressionLevel,
            password: activePassword,
            splitVolumeMB: effectiveSplitVolumeMB,
            recoveryRecordPercent: (compressFormat.supportsRecoveryRecord && includeRecoveryRecord) ? 5 : nil,
            excludeMacMetadata: excludeMacMetadata,
            deleteSourceAfterCompression: false
        )

        isProcessing = true
        progress = nil
        errorMessage = nil
        verificationResult = nil
        statusMessage = "Compressing \(items.count == 1 ? items[0].lastPathComponent : "\(items.count) items")…"
        lastOutputURL = nil

        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resultURL = try await engine.compress(
                    inputs: items,
                    outputURL: outputURL,
                    options: options
                ) { fraction in
                    Task { @MainActor [self] in
                        self.progress = fraction
                    }
                }
                if let activePassword, shouldSavePassword {
                    KeychainPasswordStore.savePassword(activePassword, for: resultURL)
                    self.refreshSavedPasswords()
                }
                self.isProcessing = false
                self.progress = nil
                self.lastOutputURL = resultURL
                self.statusMessage = "Created \(resultURL.lastPathComponent)"
                if self.revealInFinder {
                    NSWorkspace.shared.activateFileViewerSelecting([resultURL])
                }
            } catch is CancellationError, ArchiveError.cancelled {
                self.isProcessing = false
                self.progress = nil
                self.statusMessage = "Compression cancelled."
            } catch {
                self.isProcessing = false
                self.progress = nil
                self.errorMessage = error.localizedDescription
                self.statusMessage = nil
            }
        }
    }

    public func performDecompression(
        passwordOverride: String? = nil,
        selectedEntryPaths: [String]? = nil,
        saveToKeychain: Bool? = nil
    ) {
        let archives = selectedItems.filter { ArchiveFileDetector.isArchive($0) }
        let targets = archives.isEmpty ? selectedItems : archives
        guard !targets.isEmpty, !isProcessing else { return }

        let explicitPassword = passwordOverride ?? (password.isEmpty ? nil : password)
        let options = DecompressOptions(
            conflictPolicy: conflictPolicy,
            createSubfolderWhenMultiple: createSubfolderWhenMultiple,
            revealInFinder: revealInFinder,
            deleteArchiveAfterExtraction: false,
            selectedEntryPaths: selectedEntryPaths
        )
        let destination = customDestinationURL
        let entryCount = inspection?.entryCount ?? 0

        isProcessing = true
        progress = nil
        errorMessage = nil
        verificationResult = nil
        lastOutputURL = nil
        if let selectedEntryPaths, !selectedEntryPaths.isEmpty {
            statusMessage = "Extracting \(selectedEntryPaths.count) selected item(s)…"
        } else {
            statusMessage = "Extracting \(targets.count == 1 ? targets[0].lastPathComponent : "\(targets.count) archives")…"
        }

        currentTask = Task { [weak self] in
            guard let self else { return }
            var lastDest: URL?
            for (index, archive) in targets.enumerated() {
                let keychainPassword = (explicitPassword == nil && self.autoFillKeychainPasswords)
                    ? KeychainPasswordStore.password(for: archive)
                    : nil
                let activePassword = explicitPassword ?? keychainPassword

                do {
                    let dest = try await engine.decompress(
                        archiveURL: archive,
                        destinationDirectory: destination,
                        password: activePassword,
                        options: options,
                        expectedEntryCount: entryCount
                    ) { fraction in
                        Task { @MainActor [self] in
                            self.progress = fraction
                        }
                    }
                    if let usedPassword = passwordOverride,
                       !usedPassword.isEmpty,
                       (saveToKeychain ?? self.rememberPasswordInKeychain) {
                        KeychainPasswordStore.savePassword(usedPassword, for: archive)
                        self.refreshSavedPasswords()
                    }
                    lastDest = dest
                } catch ArchiveError.passwordRequired {
                    self.isProcessing = false
                    self.progress = nil
                    self.statusMessage = nil
                    self.selectedItems = Array(targets[index...])
                    self.passwordPromptRequest = PasswordPromptRequest(archiveURL: archive, isRetry: false, purpose: .extract)
                    return
                } catch ArchiveError.wrongPassword {
                    self.isProcessing = false
                    self.progress = nil
                    self.statusMessage = nil
                    self.selectedItems = Array(targets[index...])
                    let usedManual = (explicitPassword != nil)
                    self.passwordPromptRequest = PasswordPromptRequest(archiveURL: archive, isRetry: usedManual, purpose: .extract)
                    return
                } catch is CancellationError, ArchiveError.cancelled {
                    self.isProcessing = false
                    self.progress = nil
                    self.statusMessage = "Extraction cancelled."
                    return
                } catch {
                    self.isProcessing = false
                    self.progress = nil
                    self.errorMessage = error.localizedDescription
                    self.statusMessage = nil
                    return
                }
            }

            self.isProcessing = false
            self.progress = 1.0
            self.lastOutputURL = lastDest
            self.statusMessage = targets.count == 1
                ? "Extracted \(targets[0].lastPathComponent)"
                : "Extracted \(targets.count) archives"

            if self.revealInFinder, !self.isQuickExtractMode, let lastDest {
                NSWorkspace.shared.activateFileViewerSelecting([lastDest])
            }

            if self.isQuickExtractMode {
                await self.finishQuickActionIfNeeded()
            } else {
                self.progress = nil
            }
        }
    }

    private func suggestedArchiveFilename() -> String {
        let base: String
        if selectedItems.count == 1 {
            let item = selectedItems[0]
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            base = isDir ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
        } else {
            base = "Archive"
        }
        return "\(base).\(compressFormat.fileExtension)"
    }
}
