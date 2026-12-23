import Testing
import VeilCore

struct WorkspaceRootTests {
    private let home = "/Users/x"

    @Test func resolveUsesGitRootInsideRepository() {
        #expect(
            WorkspaceRoot.resolve(
                gitTopLevel: "/Users/x/devel/proj\n",
                cwd: "/Users/x/devel/proj/Sources/App")
                == "/Users/x/devel/proj")
    }

    @Test func resolveUsesCurrentDirectoryOutsideRepository() {
        let a = WorkspaceRoot.resolve(gitTopLevel: nil, cwd: "/Users/x/.config/wezterm")
        let b = WorkspaceRoot.resolve(gitTopLevel: nil, cwd: "/private/tmp")
        #expect(a == "/Users/x/.config/wezterm")
        #expect(b == "/private/tmp")
        #expect(a != b)
    }

    @Test func resolveFallsBackToCurrentDirectoryWhenGitOutputIsBlank() {
        #expect(
            WorkspaceRoot.resolve(gitTopLevel: "  \n", cwd: "/Users/x/notes/")
                == "/Users/x/notes")
    }

    @Test func resolvePreservesRootDirectory() {
        #expect(WorkspaceRoot.resolve(gitTopLevel: nil, cwd: "/") == "/")
        #expect(WorkspaceRoot.name(of: "/", home: home) == "/")
    }

    @Test func homeWorkspaceAndARepositoryCalledHomeHaveDistinctNames() {
        #expect(
            WorkspaceRoot.name(of: home, home: home)
                != WorkspaceRoot.name(of: "/Users/x/home", home: home))
    }

    @Test func homeWorkspaceIsCalledTilde() {
        #expect(WorkspaceRoot.name(of: home, home: home) == "~")
    }

    @Test func repositoryIsCalledByItsDirectory() {
        #expect(WorkspaceRoot.name(of: "/Users/x/devel/proj", home: home) == "proj")
    }

    @Test func everyRootWritesItsOwnLog() {
        let roots = [home, "/Users/x/home", "/Users/x/a/proj", "/Users/x/b/proj"]
        let logs = Set(roots.map(WorkspaceRoot.logFileName(of:)))
        #expect(logs.count == roots.count)
    }

    @Test func logIsNamedAfterTheWholePathTheWayVimNamesSwapFiles() {
        #expect(WorkspaceRoot.logFileName(of: "/Users/x/home") == "%Users%x%home.log")
    }
}
