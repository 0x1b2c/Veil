import Foundation

/// How a workspace, identified by its root directory, is resolved and named
/// to the user and on disk.
public enum WorkspaceRoot {
    /// The directory that identifies a workspace: the enclosing git
    /// repository's top-level directory when inside one, or `cwd` itself
    /// outside a repository so unrelated directories do not share a single
    /// workspace.
    public static func resolve(gitTopLevel: String?, cwd: String) -> String {
        if let gitTopLevel {
            let trimmed = gitTopLevel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return URL(fileURLWithPath: cwd).standardized.path
    }

    /// Shown in the window title while the viewer connects and in the
    /// CLI's messages: the root's directory name, or `~` for a workspace
    /// rooted at `home`. Spelling that one out as "home" would give it the
    /// same title as a directory called `home`.
    public static func name(of root: String, home: String) -> String {
        root == home ? "~" : URL(fileURLWithPath: root).lastPathComponent
    }

    /// The server's log file, unique per root: the whole path with `/`
    /// turned into `%`, the way Vim names swap and undo files, so two
    /// repositories with the same directory name never share a log.
    public static func logFileName(of root: String) -> String {
        root.replacingOccurrences(of: "/", with: "%") + ".log"
    }
}
