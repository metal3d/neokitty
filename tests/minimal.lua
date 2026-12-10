-- Minimal init for headless tests: no user config, no plugins.
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.opt.swapfile = false
vim.opt.shada = ""
