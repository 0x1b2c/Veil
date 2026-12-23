-- Applies a `veil` invocation's files, `-d`, `-R`, and `+cmd` arguments on a
-- running headless workspace nvim. Evaluated through `luaeval(script, _A)` with
-- `_A = { files, diff, readonly, cmds }`.
--
-- Files are opened through structured `vim.cmd` table calls (and Lua buffer
-- APIs for `-R`) rather than concatenated Ex strings, so filenames containing
-- newlines or quotes cannot split a command and every diff split failure aborts
-- the open. Each `+cmd` then runs independently so one failure leaves the rest
-- to run. Any swap file nvim has not decided on opens read-only and is noted in
-- the newline-joined reply.

(function(args)
  local files, diff, readonly, cmds = args[1], args[2], args[3], args[4]
  local lines = {}

  local group = vim.api.nvim_create_augroup('veil_workspace_swap', { clear = true })
  vim.api.nvim_create_autocmd('SwapExists', {
    group = group,
    callback = function(ev)
      if vim.v.swapchoice ~= '' then
        return
      end
      vim.v.swapchoice = 'o'
      table.insert(
        lines,
        ev.file
          .. ': opened read-only, a swap file was left by an '
          .. 'nvim that ended abnormally; run :recover in it to restore unsaved changes'
      )
    end,
  })

  local function fatal(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then
      vim.api.nvim_del_augroup_by_id(group)
      error(err, 0)
    end
  end

  if #files > 0 then
    if diff then
      -- Always open a diff in its own tab unless the server only has the
      -- untouched initial empty buffer.
      local reuse = vim.fn.tabpagenr('$') == 1
        and vim.fn.winnr('$') == 1
        and vim.fn.bufname('') == ''
        and not vim.bo.modified
        and vim.fn.line('$') == 1
        and vim.fn.getline(1) == ''

      fatal(vim.cmd, {
        cmd = reuse and 'edit' or 'tabedit',
        args = { vim.fn.fnameescape(files[1]) },
      })

      if #files == 1 then
        fatal(vim.cmd, { cmd = 'diffthis' })
      else
        -- Split to the right of the first file in reverse order and return
        -- after each split so windows match argument order with focus on the
        -- first, as `nvim -d` lays them out.
        for i = #files, 2, -1 do
          fatal(vim.cmd, {
            cmd = 'diffsplit',
            mods = { split = 'belowright', vertical = true },
            args = { vim.fn.fnameescape(files[i]) },
          })
          fatal(vim.cmd, { cmd = 'wincmd', args = { 'p' } })
        end
      end
    else
      local escaped = {}
      for _, file in ipairs(files) do
        table.insert(escaped, vim.fn.fnameescape(file))
      end
      fatal(vim.cmd, { cmd = 'drop', args = escaped })
    end

    if readonly then
      -- `drop` only adds later files to the arglist, and loading a buffer
      -- resets `readonly` from disk permissions, so load each buffer first.
      for _, file in ipairs(files) do
        local buf = vim.fn.bufadd(file)
        fatal(vim.fn.bufload, buf)
        vim.bo[buf].readonly = true
      end
    end
  end

  for _, cmd in ipairs(cmds) do
    local ok, err = pcall(vim.cmd, cmd)
    if not ok then
      local line = cmd .. ': ' .. (tostring(err):match('E%d+:.*') or tostring(err))
      table.insert(lines, line)
      vim.api.nvim_echo({ { line, 'ErrorMsg' } }, true, {})
    end
  end

  vim.api.nvim_del_augroup_by_id(group)
  return table.concat(lines, '\n')
end)(_A)
