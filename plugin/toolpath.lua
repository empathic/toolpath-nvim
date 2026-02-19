-- toolpath.nvim user commands

vim.api.nvim_create_user_command("ToolpathStart", function(opts)
  require("toolpath").start(opts.args ~= "" and opts.args or nil)
end, { nargs = "?", desc = "Start tracking edits (optional: actor)" })

vim.api.nvim_create_user_command("ToolpathStop", function()
  require("toolpath").stop()
end, { desc = "Stop tracking and close session" })

vim.api.nvim_create_user_command("ToolpathNote", function(opts)
  require("toolpath").note(opts.args)
end, { nargs = 1, desc = "Set intent on the current head step" })

vim.api.nvim_create_user_command("ToolpathAnnotate", function(opts)
  require("toolpath").annotate({ intent = opts.args ~= "" and opts.args or nil })
end, { nargs = "?", desc = "Annotate the current head step (optional: intent)" })

vim.api.nvim_create_user_command("ToolpathExport", function(opts)
  require("toolpath").export(opts.args ~= "" and opts.args or nil)
end, { nargs = "?", desc = "Export Toolpath document (optional: output file)" })

vim.api.nvim_create_user_command("ToolpathStatus", function()
  require("toolpath").status()
end, { desc = "Show current session status" })
