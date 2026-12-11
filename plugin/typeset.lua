if vim.g.loaded_typeset then
  return
end
vim.g.loaded_typeset = true

vim.api.nvim_create_user_command("Typeset", function(cmd)
  local ts = require("typeset")
  local arg = cmd.fargs[1] or "toggle"
  if arg == "on" then
    ts.enable(0)
  elseif arg == "off" then
    ts.disable(0)
  elseif arg == "toggle" then
    ts.toggle(0)
  elseif arg == "full" or arg == "hybrid" then
    ts.mode(arg)
  elseif arg == "mode" then
    ts.mode()
  elseif arg == "auto" then
    ts.auto()
  elseif arg == "errors" then
    ts.errors()
  else
    vim.notify("Typeset: on | off | toggle | auto | mode | full | hybrid | errors", vim.log.levels.WARN)
  end
end, {
  nargs = "?",
  complete = function()
    return { "on", "off", "toggle", "auto", "mode", "full", "hybrid", "errors" }
  end,
  desc = "Edit Markdown / LaTeX on a typeset page",
})
