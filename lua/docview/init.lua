local M = {}

M.state = {
	opts = {},
	active_handlers = {},
	cache = {},
	symbols = {},
}

local function fetch_cache()
	local file = io.open(M.state.opts.symbols_file, "r")
	if file then
		local json = file:read("*a")
		if json and json ~= "" then
			M.state.cache = vim.fn.json_decode(json)
		end
		file:close()
	end
end

local function store_cache()
	local file = io.open(M.state.opts.symbols_file, "w+")
	assert(file, "Unable to write to file: " .. vim.inspect(file))
	file:write(vim.fn.json_encode(M.state.cache))
	file:close()
	M.state.cache = {}
end

function M.clear_cache()
	os.remove(M.state.opts.symbols_file)
end

--- @param opts { filetypes: {[string]:string} }
function M.setup(opts)
	M.state.opts = opts or {}
	local active_handlers = M.state.active_handlers

	-- Attach handlers
	for ft, plugin in pairs(opts.filetypes) do
		vim.api.nvim_create_autocmd("LspAttach", {
			pattern = {"*." .. ft},
			callback = function ()
				if not active_handlers[ft] then
					active_handlers[ft] = require(plugin)
				end
			end
		})
	end

	-- Detach handlers
	for ft, _ in pairs(opts.filetypes) do
		vim.api.nvim_create_autocmd("LspDetach", {
			pattern = {"*." .. ft},
			callback = function ()
				if not active_handlers[ft] then
					active_handlers[ft] = nil
				end
			end
		})
	end

	M.state.opts.symbols_file = opts.symbols_file or vim.fn.stdpath("data") .. "/docview_cache.json"
end

--- @class Dep
--- @field ft string
--- @field direct boolean
--- @field lib string
--- @field version string

--- @return Dep[]
function M.get_all_deps()
	local libs = {}
	local handlers = M.state.active_handlers

	for ft, handler in pairs(handlers) do
		for _, dep in pairs(handler.get_deps()) do
			table.insert(libs, {
				ft = ft,
				direct = dep.direct,
				lib = dep.lib,
				version = dep.version
			})
		end
	end

	-- Show direct dependencies first
	table.sort(libs, function(l, r)
		if l.direct and not r.direct then
			return true
		elseif not l.direct and r.direct then
			return false
		end
		return l.lib < r.lib
	end)

	return libs
end

--- @class Symbol
--- @field ft   string
--- @field path string[]
--- @field kind string
--- @field info SymbolInfo?

--- @class SymbolInfo
--- @field docs string[]?
--- @field file string
--- @field line integer

--- @param ft string 
--- @param lib string 
--- @param version string 
function M.load_dep_docs(ft, lib, version)
	-- Consult cache first
	fetch_cache()
	local docs
	local cache = M.state.cache
	if cache[ft] and cache[ft][lib] and cache[ft][lib][version] then
		docs = cache[ft][lib][version]
		store_cache()
	end
	store_cache()

	if not docs then
		local handler = M.state.active_handlers[ft]
		docs = handler.load_dep(lib, version)
	end

	-- Insert into symbols
	local dict = {}
	for _, symbol in pairs(M.state.symbols) do
		dict[symbol.path] = symbol
	end
	for _, symbol in pairs(docs) do
		if not dict[symbol.path] then
			dict[symbol.path] = symbol
		end
		if not dict[symbol.path].info then
			dict[symbol.path].info = symbol.info
		end
		if symbol.info and
				not dict[symbol.path].info.docs and
				symbol.info.docs then
			dict[symbol.path].info.docs = symbol.info.docs
		end
	end

	-- Flatten dict back into list
	local symbols = {}
	for _, symbol in pairs(dict) do
		symbol.ft = ft
		table.insert(symbols, symbol)
	end

	fetch_cache()
	cache = M.state.cache
	if not cache[ft] then
		cache[ft] = {}
	end
	if not cache[ft][lib] then
		cache[ft][lib] = {}
	end
	cache[ft][lib][version] = symbols
	store_cache()

	M.state.symbols = symbols
end

local pickers = require("telescope.pickers")
local finders = require("telescope.finders")
local conf = require("telescope.config").values
local entry_display = require("telescope.pickers.entry_display")
local previewers = require("telescope.previewers")
local actions = require("telescope.actions")
local actions_state = require("telescope.actions.state")

function M.dep_picker(opts)
	local deps = M.get_all_deps()

	local displayer = entry_display.create {
		separator = " ",
		items = {
			{width = 20},
			{width = 40},
			{width = 10},
			{remaining = true},
		}
	}

	local function make_display(entry)
		local dep = entry.value
		local color, direct
		if dep.direct then
			color = "DiagnosticOk"
			direct = "Direct Dependency"
		else
			color = "DiagnosticWarn"
			direct = "Indirect Dependency"
		end
		return displayer {
			{dep.ft, color},
			{dep.lib, color},
			{dep.version, color},
			{direct, color},
		}
	end

	if not opts.tiebreak then
		opts.tiebreak = function(l, r, _)
			if l.value.direct and not r.value.direct then
				return true
			elseif r.value.direct and not l.value.direct then
				return false
			end

			return #l.value.path < #r.value.path
		end
	end
	pickers.new(opts, {
		prompt_title = "Dependency Picker",
		finder = finders.new_table {
			results = deps,
			entry_maker = function(dep)
				return {
					value = dep,
					display = make_display,
					ordinal = dep.ft .. dep.lib .. dep.version,
				}
			end,
		},
		sorter = conf.generic_sorter(),
		attach_mappings = function(buf, _)
			actions.select_default:replace(function()
				actions.close(buf)
				local dep = actions_state.get_selected_entry().value
				vim.notify("Loading " .. dep.lib .. "...")
				M.load_dep_docs(dep.ft, dep.lib, dep.version)
			end)
			return true
		end
	}):find()
end

function M.doc_picker(opts)
	local symbols = M.state.symbols

	local displayer = entry_display.create {
		separator = " ",
		items = {
			{ width = 8 },
			{ width = 15 },
			{ remaining = true }
		}
	}

	local function make_display(entry)
		local symbol = entry.value
		local mod = M.state.active_handlers[entry.value.ft]

		local highlight = mod.highlight_map[symbol.kind]
		local loc_path = {}
		table.move(symbol.path, 1, #symbol.path - 1, 1, loc_path)
		return displayer {
			{ symbol.kind, highlight },
			{ symbol.path[#symbol.path], mod.name_hl },
			{ table.concat(loc_path, mod.separator), mod.path_hl },
		}
	end

	pickers.new(opts, {
		prompt_title = "Cargo Docview Explorer",
		finder = finders.new_table{
			results = symbols,
			entry_maker = function(symbol)
				local mod = M.state.active_handlers[symbol.ft]
				local result = {
					value = symbol,
					display = make_display,
					ordinal = table.concat(symbol.path, mod.separator)
				}

				if symbol.info then
					result.filename = symbol.info.file
					result.lnum = symbol.info.line
				end

				return result
			end
		},
		sorter = conf.generic_sorter(),
		previewer = previewers.new_buffer_previewer {
			title = "Rust Documentation",
			dyn_title = function(_, entry)
				local symbol = entry.value
				return symbol.path[#symbol.path]
			end,
			define_preview = function(self, entry)
				local symbol = entry.value
				local mod = M.state.active_handlers[entry.value.ft]
				local lines
				if symbol.info and symbol.info.docs then
					lines = symbol.info.docs
				else
					lines = {
						"No docs found for `" .. table.concat(symbol.path, mod.separator) .. "`.",
						"You may need to load `" .. symbol.path[1] .. "`."
					}
				end
				vim.api.nvim_set_option_value("linebreak", true, {win = self.state.winid})
				vim.api.nvim_set_option_value("wrap", true, {win = self.state.winid})
				vim.api.nvim_set_option_value("conceallevel", 2, {win = self.state.winid})
				vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, lines)
				vim.treesitter.start(self.state.bufnr, "markdown")
			end,
		}
	}):find()
end
return M
