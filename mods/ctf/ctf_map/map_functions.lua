local S = minetest.get_translator(minetest.get_current_modname())

local readonly_map = core.path_exists(core.get_worldpath().."/readonly/map.sqlite")

local function is_in_readonly_map(dirname)
	if not readonly_map or ctf_core.settings.server_mode ~= "play" then
		return false
	end

	if not ctf_map.readonly_info then
		return true
	end

	local entry = ctf_map.readonly_info.maps[dirname]

	if entry and entry.up_to_date == nil then
		local file = assert(io.open(ctf_map.map_path[dirname] .. "/map.mts", "rb"))
		entry.up_to_date = core.sha1(file:read("*a")) == entry.sha1
		file:close()
	end

	return entry and entry.up_to_date or false
end

function ctf_map.announce_map(map)
	local msg = (minetest.colorize("#fcdb05", S("Map")) .. ": " .. minetest.colorize("#f49200", map.name) ..
	minetest.colorize("#fcdb05", " " .. S("by")) .. " " .. minetest.colorize("#f49200", map.author))
	if map.hint and map.hint ~= "" then
		msg = msg .. "\n" .. minetest.colorize("#f49200", map.hint)
	end
	minetest.chat_send_all(msg)
end

function ctf_map.place_map(mapmeta, callback)
	local dirname = mapmeta.dirname
	local schempath = ctf_map.map_path[dirname] .. "/map.mts"
	local start_time = core.get_us_time()

	mapmeta.winterized = nil

	if is_in_readonly_map(dirname) then
		if ctf_map.readonly_info then
			mapmeta.winterized = ctf_map.readonly_info.maps[dirname].winterized
		end

		core.log("action", "Using readonly map file, deleting changes to map...")
		core.delete_area(mapmeta.pos1, mapmeta.pos2)

		minetest.log("action", string.format(
			"Reset map %s in %.2fs", dirname, (minetest.get_us_time() - start_time) / 1e6
		))
	else
		local rotation = (mapmeta.rotation and mapmeta.rotation ~= "z") and "90" or "0"
		local res = minetest.place_schematic(mapmeta.pos1, schempath, rotation, {["ctf_map:chest"] = "air"})

		minetest.log("action", string.format(
			"Placed map %s in %.2fs", dirname, (minetest.get_us_time() - start_time) / 1e6
		))

		assert(res, "Unable to place schematic, does the MTS file exist? Path: " .. schempath)
	end

	for name, def in pairs(mapmeta.teams) do
		local p = def.flag_pos

		minetest.load_area(p)
		local node = minetest.get_node(p)

		if node.name ~= "ignore" and node.name ~= "ctf_modebase:flag" then
			minetest.log("error", name.."'s flag was set incorrectly, or there is no flag node placed")
		else
			minetest.set_node(vector.offset(p, 0, 1, 0), {name="ctf_modebase:flag_top_"..name, param2 = node.param2})

			-- Place flag base if needed
			if tonumber(mapmeta.map_version or "0") < 2 then
				for x = -2, 2 do
					for z = -2, 2 do
						minetest.set_node(vector.offset(p, x, -1, z), {name = def.base_node or "ctf_map:cobble"})
					end
				end
			end
		end
	end

	core.emerge_area(mapmeta.pos1, mapmeta.pos2, function(blockpos, action, calls_remaining)
		if calls_remaining <= 0 then
			-- Only relight of the finished map: mapgen resets light during this emerge. Never skip it.
			if not core.fix_light(mapmeta.pos1, mapmeta.pos2) then
				core.log("action", "[CTF Map] Failed to fix lighting")
			else
				core.log("action", "[CTF Map] Fixed lighting")
			end
		end
	end)

	ctf_map.current_map = mapmeta

	callback()
end

--
--- VOXELMANIP FUNCTIONS
--

local ID_IGNORE = minetest.CONTENT_IGNORE

---@param mapmeta table Map meta table
---@param callback function
local BARRIER_DATA = {}
function ctf_map.remove_barrier(mapmeta, callback)
	local pos1, pos2 = vector.sort(mapmeta.barrier_area.pos1, mapmeta.barrier_area.pos2)

	if not next(BARRIER_DATA) then
		if not ctf_core.settings.low_ram_mode then
			minetest.log("warning", "Barrier data wasn't generated at map placement, falling back on barrier_area method...")
		end

		local target = pos2.y
		pos2.y = pos1.y

		local interval = 0
		while pos2.y < target do
			pos1.y = math.min(pos1.y, target-1)
			pos2.y = math.min(pos1.y + 10, target)

			minetest.after(0 + interval, function(p1, p2)
				local vm = VoxelManip(p1, p2)
				local data = vm:get_data()

				for i, id in pairs(data) do
					local done = false

					for barriernode_id, replacement_id in pairs(ctf_map.barrier_nodes) do
						if id == barriernode_id then

							data[i] = replacement_id
							done = true
							break
						end
					end

					if not done then
						data[i] = ID_IGNORE
					end
				end

				vm:set_data(data)
				vm:write_to_map(false)

				if p2.y == target then
					local liqvm = VoxelManip(mapmeta.pos1, mapmeta.pos2)
					liqvm:update_liquids()
				end
			end, pos1:copy(), pos2:copy())

			interval = interval + 0.5
			pos1.y = pos1.y + 10
		end

		minetest.log("action", "Clearing barriers using mapmeta.barrier_area, will take around "..(interval).." seconds")
		minetest.after(interval/2, callback)
	else
		local vm = VoxelManip(pos1, pos2)
		local data = vm:get_data()

		for i, cid in pairs(BARRIER_DATA) do
			data[i] = cid
		end

		BARRIER_DATA = {} -- no longer needed

		vm:set_data(data)
		vm:update_liquids()
		vm:write_to_map(false)
		minetest.after(0, callback)
	end
end


local NAME_AIR = "air"
local NAME_WATER = "default:water_source"
local NAME_IGNORE = "ignore"
local NAME_TRAP_CHEST = "ctf_trapchest:trapchest"
local NAME_CHEST = "ctf_map:chest"

ctf_map.chest_replaceable = {
	[NAME_AIR] = true,
	[NAME_WATER] = true,
}

-- Equivalent to indexing the original flat `data` table at the row-major index
-- (z, y, x) over the emerged `pos1..pos2` window, without materialising that
-- multi-million-entry Lua table. Out-of-range indices yield nil, as in Lua.
local function flat_name_at(vm, vi, pos1, Nx, Ny, Nz)
	if vi < 1 or vi > Nx * Ny * Nz then
		return nil
	end
	local k = vi - 1
	local x = k % Nx + pos1.x
	local y = math.floor(k / Nx) % Ny + pos1.y
	local z = math.floor(k / Ny / Nx) + pos1.z
	return vm:get_node_at({x = x, y = y, z = z}).name
end

local function get_place_positions(a, vm, pos1, pos2)
	if a.amount <= 0 then return {} end

	local Nx = pos2.x - pos1.x + 1
	local Ny = pos2.y - pos1.y + 1
	local Nz = pos2.z - pos1.z + 1

	local Sx = math.min(a.pos1.x, a.pos2.x)
	local Mx = math.max(a.pos1.x, a.pos2.x) - Sx + 1

	local Sy = math.min(a.pos1.y, a.pos2.y)
	local My = math.max(a.pos1.y, a.pos2.y) - Sy + 1

	local Sz = math.min(a.pos1.z, a.pos2.z)
	local Mz = math.max(a.pos1.z, a.pos2.z) - Sz + 1

	local replaceable = ctf_map.chest_replaceable
	local ret = {}
	local random_state = {}
	local random_count = Mx * My * Mz

	local math_random = math.random
	local math_floor = math.floor
	local table_insert = table.insert

	while random_count > 0 do
		local pos = math_random(1, random_count)
		pos = random_state[pos] or pos

		local x = pos % Mx + Sx
		local y = math_floor(pos / Mx) % My + Sy
		local z = math_floor(pos / My / Mx) + Sz

		local vi = (z - pos1.z) * Ny * Nx + (y - pos1.y) * Nx + (x - pos1.x) + 1
		local name_here = flat_name_at(vm, vi, pos1, Nx, Ny, Nz)
		if replaceable[name_here] then
			local name_below = flat_name_at(vm,
				(z - pos1.z) * Ny * Nx + (y - 1 - pos1.y) * Nx + (x - pos1.x) + 1,
				pos1, Nx, Ny, Nz)
			if name_below ~= NAME_IGNORE and not replaceable[name_below] then
				local name_above = flat_name_at(vm,
					(z - pos1.z) * Ny * Nx + (y + 1 - pos1.y) * Nx + (x - pos1.x) + 1,
					pos1, Nx, Ny, Nz)
				if replaceable[name_above] then
					table_insert(ret, {vi = vi, x = x, y = y, z = z})
					if #ret >= a.amount then
						return ret
					end
				end
			end
		end

		random_state[pos] = random_state[random_count] or random_count
		random_state[random_count] = nil
		random_count = random_count - 1
	end

	return ret
end

local function set_vm_node_name(vm, pos, name, clear_param2)
	local node = vm:get_node_at(pos)
	node.name = name
	if clear_param2 then
		node.param2 = 0
	end
	vm:set_node_at(pos, node)
end

-- Sparse counterpart of prepare_nodes: C-level find_nodes_in_area returns only
-- the matching positions, then the original operations are replayed in the
-- original ascending flat-index order. `op_by_cid` is keyed by content ID so
-- aliases and blacklist/team-chest collisions resolve exactly as before.
local function prepare_nodes_sparse(vm, found, op_by_cid, team_chest_items, Nx, Ny, pos1, mutated_vi)
	local ops = {}
	local get_name = core.get_name_from_content_id
	for cid, op in pairs(op_by_cid) do
		local name = get_name(cid)
		for _, pos in ipairs(found[name] or {}) do
			local vi = (pos.z - pos1.z) * Ny * Nx + (pos.y - pos1.y) * Nx + (pos.x - pos1.x) + 1
			ops[#ops + 1] = {vi = vi, pos = pos, cid = cid, op = op}
		end
	end
	table.sort(ops, function(a, b) return a.vi < b.vi end)

	for _, o in ipairs(ops) do
		if o.op == false then
			-- Only `data[i]` (content) changed in the original; preserve param1/param2.
			set_vm_node_name(vm, o.pos, NAME_AIR, false)
			mutated_vi[o.vi] = true
		else
			o.op.on_construct(o.pos)
			local inv = core.get_meta(o.pos):get_inventory()
			inv:set_list("main", team_chest_items)
			inv:set_list("pro", {})
			inv:set_list("helper", {})
		end
	end
end

local function place_treasure_chests_sparse(mapmeta, vm, pos1, pos2, treasurefy_node_callback, mutated_vi)
	for i, a in pairs(mapmeta.chests) do
		local place_positions = get_place_positions(a, vm, pos1, pos2)

		for _, pos in ipairs(place_positions) do
			set_vm_node_name(vm, pos, NAME_CHEST, true)
			mutated_vi[pos.vi] = true

			-- Treasurefy (same map-side calls as before, in the same order).
			core.registered_nodes[NAME_CHEST].on_construct(pos)

			local inv = minetest.get_meta(pos):get_inventory()
			inv:set_list("main", {})
			if treasurefy_node_callback then
				treasurefy_node_callback(inv)
			end
		end

		if #place_positions < a.amount then
			minetest.log("error",
				string.format("[MAP] Couldn't place %d of the %d chests needed to place in zone %d (%s - %s)",
					a.amount - #place_positions,
					a.amount,
					i,
					core.pos_to_string(pos1, 0),
					core.pos_to_string(pos2, 0)
				)
			)
		end
	end
end

local function place_trap_chests_sparse(mapmeta, vm, pos1, pos2, mutated_vi)
	if not mapmeta.trap_chests or not core.registered_nodes[NAME_TRAP_CHEST] then
		return
	end

	for i, a in pairs(mapmeta.trap_chests) do
		local place_positions = get_place_positions(a, vm, pos1, pos2)

		for _, pos in ipairs(place_positions) do
			set_vm_node_name(vm, pos, NAME_TRAP_CHEST, true)
			mutated_vi[pos.vi] = true
		end

		if #place_positions < a.amount then
			minetest.log("error",
				string.format("[MAP] Couldn't place %d of the %d trap chests needed in zone %d (%s - %s)",
					a.amount - #place_positions,
					a.amount,
					i,
					core.pos_to_string(pos1, 0),
					core.pos_to_string(pos2, 0)
				)
			)
		end
	end
end

-- Original generate_barrier_data runs after prepare_nodes and chest placement,
-- so positions overwritten by either are excluded here.
local function generate_barrier_data_sparse(found, barrier_rep_by_name, Nx, Ny, pos1, mutated_vi)
	BARRIER_DATA = {}
	for name, rep in pairs(barrier_rep_by_name) do
		for _, pos in ipairs(found[name] or {}) do
			local vi = (pos.z - pos1.z) * Ny * Nx + (pos.y - pos1.y) * Nx + (pos.x - pos1.x) + 1
			if not mutated_vi[vi] then
				BARRIER_DATA[vi] = rep
			end
		end
	end
end

function ctf_map.prepare_map_nodes(mapmeta, treasurefy_node_callback, team_chest_items, blacklisted_nodes)
	local vm = VoxelManip()
	local pos1, pos2 = vm:read_from_map(mapmeta.pos1, mapmeta.pos2)
	local Nx = pos2.x - pos1.x + 1
	local Ny = pos2.y - pos1.y + 1

	-- Team chests override blacklisted nodes
	local op_by_cid = {}
	for _, name in ipairs(blacklisted_nodes) do
		op_by_cid[core.get_content_id(name)] = false
	end
	for _, team in ipairs(ctf_teams.teamlist) do
		if not ctf_teams.team[team].not_playing then
			local name = "ctf_teams:chest_" .. team
			op_by_cid[core.get_content_id(name)] = core.registered_nodes[name]
		end
	end

	-- Find everything in one map scan
	local names = {}
	local seen = {}
	local barrier_rep_by_name = {}
	local function add_name(name)
		if name and not seen[name] then
			seen[name] = true
			names[#names + 1] = name
		end
	end
	for cid in pairs(op_by_cid) do
		add_name(core.get_name_from_content_id(cid))
	end
	if not ctf_core.settings.low_ram_mode then
		for cid, rep in pairs(ctf_map.barrier_nodes) do
			local name = core.get_name_from_content_id(cid)
			if name then
				add_name(name)
				barrier_rep_by_name[name] = rep
			end
		end
	end

	local found = #names > 0 and core.find_nodes_in_area(pos1, pos2, names, true) or {}
	local mutated_vi = {}

	prepare_nodes_sparse(vm, found, op_by_cid, team_chest_items, Nx, Ny, pos1, mutated_vi)
	place_treasure_chests_sparse(mapmeta, vm, pos1, pos2, treasurefy_node_callback, mutated_vi)
	place_trap_chests_sparse(mapmeta, vm, pos1, pos2, mutated_vi)

	if not ctf_core.settings.low_ram_mode then
		generate_barrier_data_sparse(found, barrier_rep_by_name, Nx, Ny, pos1, mutated_vi)
	end

	vm:update_liquids()
	-- No relight here: place_map's emerge_area callback runs fix_light after this.
	vm:write_to_map(false)
end
