-- Usage: NVIM_APPNAME=bbr-m27 nvim --headless -l nvim_dump.lua <out> <lang> <file> [<lang> <file> ...]
-- Mirrors vim/treesitter/highlighter.lua: priority, then tree order (_subpriority), then insertion order.
local nts = vim.fn.stdpath('data') .. '/site/pack/m27/start/nvim-treesitter'
vim.opt.rtp:prepend(nts .. '/runtime')
vim.opt.rtp:prepend(nts)
-- BBR_QUERY_OVERRIDE puts a directory of queries first, such as the upstream M13 queries that bbr uses.
if vim.env.BBR_QUERY_OVERRIDE then vim.opt.rtp:prepend(vim.env.BBR_QUERY_OVERRIDE) end
for _, f in ipairs({ 'filetypes', 'query_predicates' }) do dofile(nts .. '/plugin/' .. f .. '.lua') end
-- A colour scheme can add its own queries, as catppuccin/nvim does in after/queries/css. Compare without them.
-- Runtime file search also reads start packages through 'packpath', so clear it too.
for _, dir in ipairs(vim.api.nvim_list_runtime_paths()) do
  if dir:find('/pack/', 1, true) and not dir:find('nvim-treesitter', 1, true) then vim.opt.rtp:remove(dir) end
end
vim.o.packpath = ''
local Range = require('vim.treesitter._range')
local out = assert(io.open(arg[1], 'w'))
local i = 2
while arg[i] do
  local lang, file = arg[i], arg[i + 1]
  i = i + 2
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = vim.fn.readfile(file, 'b')
  if lines[#lines] == '' then table.remove(lines) end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  local parser = vim.treesitter.get_parser(buf, lang)
  parser:parse(true)
  -- best[row][col] = { prio, sub, order, name }
  local best = {}
  local order = 0
  local sub = 0
  parser:for_each_tree(function(tstree, tree)
    local q = vim.treesitter.query.get(tree:lang(), 'highlights')
    if not q then return end
    sub = sub + 1
    local region = tstree:included_ranges(true)
    for id, node, metadata in q:iter_captures(tstree:root(), buf, 0, -1) do
      local name = q.captures[id]
      if not vim.startswith(name, '_') and name ~= 'spell' and name ~= 'nospell' and name ~= 'conceal' then
        local prio = vim._tointeger(metadata.priority or metadata[id] and metadata[id].priority) or 100
        local outer = vim.treesitter.get_range(node, buf, metadata and metadata[id])
        for _, r in ipairs(region) do
          local x = Range.intersection(r, outer)
          if x then
            local sr, sc, er, ec = Range.unpack4(x)
            order = order + 1
            for row = sr, er do
              local line = lines[row + 1]
              if line then
                local c0 = row == sr and sc or 0
                local c1 = row == er and ec or #line
                if c1 > #line then c1 = #line end
                best[row] = best[row] or {}
                for col = c0, c1 - 1 do
                  local cur = best[row][col]
                  if not cur or prio > cur[1] or (prio == cur[1] and (sub > cur[2] or (sub == cur[2] and order > cur[3]))) then
                    best[row][col] = { prio, sub, order, name .. '\t' .. tree:lang() }
                  end
                end
              end
            end
          end
        end
      end
    end
  end)
  out:write('file\t', file, '\t', lang, '\n')
  for row = 0, #lines - 1 do
    local b = best[row]
    if b then
      local col, line = 0, lines[row + 1]
      while col < #line do
        local cur = b[col] and b[col][4]
        local start = col
        while col < #line and (b[col] and b[col][4]) == cur do col = col + 1 end
        if cur then out:write(row + 1, '\t', start, '\t', col, '\t', cur, '\n') end
      end
    end
  end
end
out:close()
