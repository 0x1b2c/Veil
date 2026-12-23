import Foundation
import PackagePlugin

@main
struct EmbedLuaPlugin: BuildToolPlugin {
    func createBuildCommands(
        context: PluginContext,
        target: Target
    ) async throws -> [Command] {
        let luaFile = context.package.directoryURL
            .appending(path: "Sources/VeilCore/workspace-apply.lua")
        let outputFile = context.pluginWorkDirectoryURL
            .appending(path: "WorkspaceApplyScript.swift")

        return [
            .buildCommand(
                displayName: "Embed workspace-apply.lua into WorkspaceApplyScript.swift",
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    """
                    set -eu
                    input="$1"
                    output="$2"
                    if /usr/bin/grep -q '\"\"\"###' "$input"; then
                        echo "EmbedLuaPlugin: $input contains the Swift raw-string closing delimiter" >&2
                        exit 1
                    fi
                    {
                        printf '// Generated from workspace-apply.lua by EmbedLuaPlugin; do not edit.\\n'
                        printf 'enum WorkspaceApplyScript {\\n'
                        printf '    static let lua = ###\"\"\"\\n'
                        /bin/cat "$input"
                        printf '\\n\"\"\"###\\n'
                        printf '}\\n'
                    } > "$output"
                    """,
                    "embed-lua",
                    luaFile.path,
                    outputFile.path,
                ],
                inputFiles: [luaFile],
                outputFiles: [outputFile]
            )
        ]
    }
}
