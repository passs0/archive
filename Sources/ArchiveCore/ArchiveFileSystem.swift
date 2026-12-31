import Foundation

public enum ArchiveFileSystem {
    /// Ensures extracted directories (excluding symlinks) have owner read/write/execute permissions (`0o700`)
    /// so `FileManager.moveItem` and `FileManager.removeItem` succeed on read-only (`0555`) archive directories.
    public static func ensureDirectoriesWritable(under root: URL) {
        let fm = FileManager.default
        makeDirectoryOwnerWritableIfNeeded(at: root, fm: fm)

        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return }

        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true else { continue }
            makeDirectoryOwnerWritableIfNeeded(at: url, fm: fm)
        }
    }

    /// Removes `url`, restoring owner write/execute permissions on read-only directories if initial removal fails.
    public static func removeItemEnsuringWritable(at url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if (try? fm.removeItem(at: url)) != nil { return }
        ensureDirectoriesWritable(under: url)
        try? fm.removeItem(at: url)
    }

    private static func makeDirectoryOwnerWritableIfNeeded(at url: URL, fm: FileManager) {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return }
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let perms = attrs[.posixPermissions] as? Int,
              (perms & 0o700) != 0o700 else { return }
        try? fm.setAttributes([.posixPermissions: perms | 0o700], ofItemAtPath: url.path)
    }
}
