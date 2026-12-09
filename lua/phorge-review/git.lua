local M = {}

local function git(root, args, opts)
  local cmd = { 'git' }
  if root then
    vim.list_extend(cmd, { '-C', root })
  end
  vim.list_extend(cmd, args)
  local r = vim.system(cmd, { text = true, env = opts and opts.env, stdin = opts and opts.stdin }):wait()
  if r.code ~= 0 then
    return nil, vim.trim(r.stderr or '')
  end
  if opts and opts.raw then
    return r.stdout
  end
  return vim.trim(r.stdout or '')
end

function M.root(dir)
  return (git(dir, { 'rev-parse', '--show-toplevel' }))
end

function M.commit_exists(root, sha)
  return git(root, { 'cat-file', '-e', sha .. '^{commit}' }) ~= nil
end

function M.tree_exists(root, sha)
  return git(root, { 'cat-file', '-e', sha .. '^{tree}' }) ~= nil
end

function M.ref_exists(root, ref)
  return git(root, { 'rev-parse', '--verify', '--quiet', ref }) ~= nil
end

function M.merge_base(root, ref)
  return (git(root, { 'merge-base', ref, 'HEAD' }))
end

--- Where `HEAD` forked from `ref`, even if `ref` was amended or rebased since
--- (found through the reflog of `ref`); the merge base when there is none.
function M.fork_point(root, ref)
  return (git(root, { 'merge-base', '--fork-point', ref, 'HEAD' })) or M.merge_base(root, ref)
end

local function trailer_revision(text)
  return tonumber(text:match('Differential Revision:%s*%S-/D(%d+)') or text:match('Differential Revision:%s*D(%d+)'))
end

--- Revision ID of the current branch: the newest `Differential Revision:`
--- trailer among its commits (those not on the default branch), else the one
--- of HEAD, if any.
function M.branch_revision(root)
  for _, ref in ipairs({ 'origin/HEAD', 'origin/master', 'origin/main', 'master', 'main' }) do
    if M.ref_exists(root, ref) then
      local id = trailer_revision(git(root, { 'log', '--format=%B', ref .. '..HEAD' }) or '')
      if id then
        return id
      end
      break
    end
  end
  return trailer_revision(git(root, { 'log', '-1', '--format=%B' }) or '')
end

function M.current_branch(root)
  return (git(root, { 'rev-parse', '--abbrev-ref', 'HEAD' }))
end

--- The branch the current one is stacked on: its upstream, unless that is just
--- the remote copy of the current branch (as after `git push -u`).
function M.parent_branch(root)
  local upstream = git(root, { 'rev-parse', '--abbrev-ref', '@{upstream}' })
  local branch = M.current_branch(root)
  if upstream and upstream ~= '' and branch and upstream:sub(-#branch - 1) ~= '/' .. branch then
    return upstream
  end
end

local NAME_STATUS = { A = 'A', M = 'M', T = 'M', D = 'D', R = 'R', C = 'C' }

--- Files that differ between `base` and the working tree, including untracked
--- files, as `{ status, path, old_path }` sorted by path.
function M.changed_files(root, base)
  local files = {}
  -- NUL-separated output keeps unusual paths (non-ASCII, tabs, quotes) verbatim
  -- instead of C-quoting them. Entries are `status, path` or, for renames and
  -- copies, `status, old_path, path`.
  local out = git(root, { 'diff', '--name-status', '-z', '-M', base }, { raw = true }) or ''
  local fields = vim.split(out, '\0', { plain = true })
  local i = 1
  while i < #fields do
    local status = NAME_STATUS[fields[i]:sub(1, 1)]
    if status == 'R' or status == 'C' then
      files[#files + 1] = { status = status, path = fields[i + 2], old_path = fields[i + 1] }
      i = i + 3
    else
      if status then
        files[#files + 1] = { status = status, path = fields[i + 1] }
      end
      i = i + 2
    end
  end
  local others = git(root, { 'ls-files', '-z', '--others', '--exclude-standard' }, { raw = true }) or ''
  for path in vim.gsplit(others, '\0', { plain = true, trimempty = true }) do
    files[#files + 1] = { status = 'A', path = path }
  end
  table.sort(files, function(a, b)
    return a.path < b.path
  end)
  return files
end

--- Whether any of `paths` differs between `base` and the working tree or is
--- untracked.
function M.has_changes(root, base, paths)
  local diff = { 'diff', '--name-only', base, '--' }
  local others = { 'ls-files', '--others', '--exclude-standard', '--' }
  vim.list_extend(diff, paths)
  vim.list_extend(others, paths)
  return (git(root, diff) or '') ~= '' or (git(root, others) or '') ~= ''
end

--- Contents of `path` at `rev`, or nil if it does not exist there.
function M.show(root, rev, path)
  return (git(root, { 'show', rev .. ':' .. path }, { raw = true }))
end

--- Writes the tree of `base` with the unified diff `patch` applied to
--- `<dir>/index` and returns its tree object. Neither the working tree, `HEAD`
--- nor the repository's index change.
function M.build_tree(root, base, patch, dir)
  vim.fn.mkdir(dir, 'p')
  local index = vim.fs.joinpath(dir, 'index')
  os.remove(index)
  local opts = { env = { GIT_INDEX_FILE = index } }
  local _, err = git(root, { 'read-tree', base }, opts)
  if err then
    return nil, err
  end
  opts.stdin = patch
  _, err = git(root, { 'apply', '--cached', '--whitespace=nowarn', '-' }, opts)
  if err then
    return nil, err
  end
  opts.stdin = nil
  return git(root, { 'write-tree' }, opts)
end

--- Hunks of `path` between `base` and `target`: the tree object or commit
--- given, or the working tree.
function M.hunks(root, base, path, target)
  -- A configured external diff tool or forced colour would break the parsing.
  local args = { 'diff', '--no-ext-diff', '--no-color', '-U0', base }
  if target then
    args[#args + 1] = target
  end
  vim.list_extend(args, { '--', path })
  local out = git(root, args) or ''
  local hunks = {}
  for os_, oc, ns_, nc in ('\n' .. out):gmatch('\n@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@') do
    hunks[#hunks + 1] = {
      old_start = tonumber(os_),
      old_count = oc == '' and 1 or tonumber(oc),
      new_start = tonumber(ns_),
      new_count = nc == '' and 1 or tonumber(nc),
    }
  end
  return hunks
end

return M
