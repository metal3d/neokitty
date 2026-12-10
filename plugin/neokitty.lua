if vim.g.loaded_neokitty then
  return
end
vim.g.loaded_neokitty = 1

-- `plugin/` is sourced before user config: only register the commands here.
-- `setup()` is called by the user config (or lazily on first terminal).
require("neokitty").lazy_setup()
