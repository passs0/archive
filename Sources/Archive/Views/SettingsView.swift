import ArchiveCore
import SwiftUI

public struct SettingsView: View {
    @Bindable var viewModel: ArchiveViewModel
    @State private var isDefaultHandler = DefaultArchiveHandler.isDefault

    public init(viewModel: ArchiveViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            compressionTab
                .tabItem {
                    Label("Compression", systemImage: "archivebox")
                }

            extractionTab
                .tabItem {
                    Label("Extraction", systemImage: "shippingbox.and.arrow.backward")
                }

            toolsTab
                .tabItem {
                    Label("Tools", systemImage: "terminal")
                }

            passwordsTab
                .tabItem {
                    Label("Passwords", systemImage: "key")
                }
        }
        .frame(width: 480, height: 340)
    }

    private var generalTab: some View {
        Form {
            Section {
                HStack {
                    if isDefaultHandler {
                        Label("Archive opens your archives", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Make Archive the default app for archives") {
                            Task {
                                await DefaultArchiveHandler.makeDefault()
                                isDefaultHandler = DefaultArchiveHandler.isDefault
                            }
                        }
                    }
                    Spacer()
                }
            } footer: {
                Text("Double-click an archive in Finder to extract it next to itself.")
            }
            Toggle("Reveal output in Finder when finished", isOn: $viewModel.revealInFinder)
        }
        .onAppear { isDefaultHandler = DefaultArchiveHandler.isDefault }
        .formStyle(.grouped)
    }

    private var compressionTab: some View {
        Form {
            Picker("Default Format", selection: $viewModel.compressFormat) {
                ForEach(CompressionFormat.allCases) { format in
                    Text(format.rawValue).tag(format)
                }
            }
            Picker("Default Level", selection: $viewModel.compressionLevel) {
                ForEach(CompressionLevel.allCases) { level in
                    Text(level.rawValue).tag(level)
                }
            }
            Toggle("Exclude .DS_Store & macOS resource forks", isOn: $viewModel.excludeMacMetadata)
        }
        .formStyle(.grouped)
    }

    private var extractionTab: some View {
        Form {
            Picker("When File Exists", selection: $viewModel.conflictPolicy) {
                ForEach(ConflictPolicy.allCases) { policy in
                    Text(policy.rawValue).tag(policy)
                }
            }
            Toggle("Create subfolder when archive has multiple top-level items", isOn: $viewModel.createSubfolderWhenMultiple)
        }
        .formStyle(.grouped)
    }

    private var toolsTab: some View {
        Form {
            Section("Core CLI Tools") {
                toolRow("unar", url: viewModel.tools.unar, installHint: "Optional: encrypted RAR, split volumes")
                toolRow("lsar", url: viewModel.tools.lsar, installHint: "brew install unar")
                toolRow("zip", url: viewModel.tools.zip, installHint: "Built-in macOS")
                toolRow("tar", url: viewModel.tools.tar, installHint: "Built-in macOS")
                toolRow("ditto", url: viewModel.tools.ditto, installHint: "Built-in macOS")
                toolRow("hdiutil", url: viewModel.tools.hdiutil, installHint: "Built-in macOS")
                toolRow("pkgutil", url: viewModel.tools.pkgutil, installHint: "Built-in macOS")
            }

            Section {
                toolRow("zstd", url: viewModel.tools.zstd, installHint: "brew install zstd")
                toolRow("xz", url: viewModel.tools.xz, installHint: "brew install xz")
                toolRow("7zz / 7z", url: viewModel.tools.sevenZip, installHint: "brew install sevenzip")
                toolRow("innoextract", url: viewModel.tools.innoextract, installHint: "brew install innoextract")
                toolRow("rar", url: viewModel.tools.rar, installHint: "brew install --cask rar")
            } header: {
                Text("Optional Format Tools")
            } footer: {
                HStack {
                    if viewModel.tools.unar == nil {
                        if viewModel.isInstallingEngine {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button("Download unar Engine…") {
                                viewModel.installUnarEngine()
                            }
                            .controlSize(.small)
                        }
                    }
                    Spacer()
                    Button("Verify Tools") {
                        viewModel.refreshTools()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var passwordsTab: some View {
        Form {
            Section {
                Toggle("Auto-unlock using saved Keychain passwords", isOn: $viewModel.autoFillKeychainPasswords)
                Toggle("Remember new passwords in Keychain", isOn: $viewModel.rememberPasswordInKeychain)
            }

            Section {
                if viewModel.savedKeychainPasswords.isEmpty {
                    Text("No saved archive passwords in Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.savedKeychainPasswords) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.archiveName)
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                Text(entry.account)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                viewModel.deleteSavedPassword(entry)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove password from Keychain")
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Saved Archive Passwords")
                    Spacer()
                    if !viewModel.savedKeychainPasswords.isEmpty {
                        Button("Clear All", role: .destructive) {
                            viewModel.clearSavedPasswords()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .onAppear { viewModel.refreshSavedPasswords() }
        .formStyle(.grouped)
    }

    private func toolRow(_ name: String, url: URL?, installHint: String) -> some View {
        HStack {
            Text(name)
                .fontWeight(.medium)
            Spacer()
            if let url {
                let label = viewModel.tools.isBundled(url) ? "Bundled" : url.path
                Label(label, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(installHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
