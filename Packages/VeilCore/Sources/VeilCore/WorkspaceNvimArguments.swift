import Foundation

/// Carries a `veil` invocation's nvim arguments over to a workspace nvim
/// that is already running.
///
/// Locally those arguments go to a fresh nvim's command line. A workspace
/// server was started long before, so the files and the few arguments that
/// still mean something afterwards are translated into ex commands and
/// evaluated on the server in one `nvim --server <addr> --remote-expr`
/// call. `--remote` cannot do this: it treats every argument, `-d` and
/// `+10` included, as a file name to open.
///
/// Three arguments are translated: `+cmd` runs `cmd` once the files are
/// open, `-R` marks every given file read-only, and `-d` opens the files
/// side by side in diff mode in a new tab, as `nvim -d` lays them out.
/// Every other option only takes effect while nvim starts (`-u`, `-i`,
/// `--clean`, ...) or is not translated, and is refused rather than
/// silently dropped.
///
/// Only opening the files has to succeed. As with a local `nvim +cmd`, a
/// command that fails afterwards does not undo the open or stop the
/// commands after it: each failure is recorded in nvim's message history
/// and returned in the reply, one `<command>: <error>` per line.
///
/// A file whose swap file was left by an nvim that ended abnormally does
/// not fail the open. A local nvim would ask whether to recover it, but
/// the server has no one to ask, so the file opens read-only, the swap
/// file is kept, and the reply carries a line suggesting `:recover`. A
/// choice nvim already made for the swap file (for one an nvim still
/// running holds, it edits anyway with a warning) is left as it is.
public enum WorkspaceNvimArguments {
    public struct UnsupportedArgument: Error, Equatable {
        public var argument: String

        public init(argument: String) {
            self.argument = argument
        }

        public var message: String {
            "'\(argument)' cannot be applied to a workspace: files are sent to an nvim that is "
                + "already running, and only +cmd, -R and -d can be translated for it"
        }
    }

    /// The Vimscript expression that opens the files and applies the
    /// arguments on the server, or nil when there is nothing to send.
    /// Relative paths resolve against `cwd`, the directory `veil` ran in,
    /// since the server's own working directory may differ.
    public static func remoteExpression(
        for nvimArgs: [String], cwd: String
    ) throws(UnsupportedArgument) -> String? {
        let request = try parse(nvimArgs, cwd: cwd)
        guard !request.files.isEmpty || !request.commands.isEmpty else { return nil }
        let filesArg = "[" + request.files.map(vimDoubleQuoted).joined(separator: ", ") + "]"
        let diffArg = request.diff ? "v:true" : "v:false"
        let readonlyArg = request.readonly ? "v:true" : "v:false"
        let commandsArg = "[" + request.commands.map(vimDoubleQuoted).joined(separator: ", ") + "]"
        return "luaeval(" + vimDoubleQuoted(applyScript) + ", ["
            + [filesArg, diffArg, readonlyArg, commandsArg].joined(separator: ", ") + "])"
    }

    /// The lines of a reply to `remoteExpression`: each failed command as
    /// `<command>: <error>`, after a line for each file opened read-only
    /// because of a swap file.
    public static func commandFailures(inReply reply: String) -> [String] {
        reply.split(separator: "\n").map(String.init)
    }

    /// Takes `[files, diff, readonly, cmds]` in `_A`. Opens every file using
    /// structured `vim.cmd` table calls (and Lua buffer APIs for `-R`), so a
    /// filename containing newlines or quotes can never split an Ex command
    /// and every diff split failure aborts the open. Then runs each `+cmd`
    /// independently so one failure leaves the rest to run. Throughout, a
    /// swap file nvim has not decided on opens its file read-only and is
    /// noted. Returns the notes and failures joined by newlines.
    private static let applyScript = """
        (function(a) \
        local files, diff, readonly, cmds = a[1], a[2], a[3], a[4] \
        local lines = {} \
        local group = vim.api.nvim_create_augroup("veil_workspace_swap", {clear = true}) \
        vim.api.nvim_create_autocmd("SwapExists", {group = group, callback = function(ev) \
        if vim.v.swapchoice ~= "" then return end \
        vim.v.swapchoice = "o" \
        table.insert(lines, ev.file .. ": opened read-only, a swap file was left by an " \
        .. "nvim that ended abnormally; run :recover in it to restore unsaved changes") \
        end}) \
        local function fatal(fn, ...) \
        local ok, err = pcall(fn, ...) \
        if not ok then vim.api.nvim_del_augroup_by_id(group) error(err, 0) end \
        end \
        if #files > 0 then \
        if diff then \
        local reuse = vim.fn.tabpagenr("$") == 1 and vim.fn.winnr("$") == 1 \
        and vim.fn.bufname("") == "" and not vim.bo.modified \
        and vim.fn.line("$") == 1 and vim.fn.getline(1) == "" \
        fatal(vim.cmd, {cmd = reuse and "edit" or "tabedit", args = {vim.fn.fnameescape(files[1])}}) \
        if #files == 1 then \
        fatal(vim.cmd, {cmd = "diffthis"}) \
        else \
        for i = #files, 2, -1 do \
        fatal(vim.cmd, {cmd = "diffsplit", mods = {split = "belowright", vertical = true}, args = {vim.fn.fnameescape(files[i])}}) \
        fatal(vim.cmd, {cmd = "wincmd", args = {"p"}}) \
        end \
        end \
        else \
        local escaped = {} \
        for _, f in ipairs(files) do table.insert(escaped, vim.fn.fnameescape(f)) end \
        fatal(vim.cmd, {cmd = "drop", args = escaped}) \
        end \
        if readonly then \
        for _, f in ipairs(files) do \
        local buf = vim.fn.bufadd(f) \
        fatal(vim.fn.bufload, buf) \
        vim.bo[buf].readonly = true \
        end \
        end \
        end \
        for _, cmd in ipairs(cmds) do \
        local ok, err = pcall(vim.cmd, cmd) \
        if not ok then \
        local line = cmd .. ": " .. (tostring(err):match("E%d+:.*") or tostring(err)) \
        table.insert(lines, line) \
        vim.api.nvim_echo({{line, "ErrorMsg"}}, true, {}) \
        end end \
        vim.api.nvim_del_augroup_by_id(group) \
        return table.concat(lines, "\\n") end)(_A)
        """

    private struct Request {
        var files: [String] = []
        /// `+cmd` arguments with the `+` removed, in the order given.
        var commands: [String] = []
        var readonly = false
        var diff = false
    }

    private static func parse(
        _ nvimArgs: [String], cwd: String
    ) throws(UnsupportedArgument) -> Request {
        var request = Request()
        var optionsEnded = false
        for arg in nvimArgs {
            if optionsEnded || !(arg.hasPrefix("-") || arg.hasPrefix("+")) {
                request.files.append(arg.hasPrefix("/") ? arg : cwd + "/" + arg)
                continue
            }
            switch arg {
            case "--": optionsEnded = true
            case "-R": request.readonly = true
            case "-d": request.diff = true
            case _ where arg.hasPrefix("+"):
                // A bare `+` means the last line, as it does for nvim.
                let command = String(arg.dropFirst())
                request.commands.append(command.isEmpty ? "$" : command)
            default:
                throw UnsupportedArgument(argument: arg)
            }
        }
        return request
    }

    /// A double-quoted Vimscript string literal: encodes backslashes, double
    /// quotes, and line breaks as escape sequences so the expression sent to
    /// `--remote-expr` never contains raw newlines.
    private static func vimDoubleQuoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }
}
