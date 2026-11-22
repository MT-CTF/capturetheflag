local trapchest = {}

local TRAP_DAMAGE = 150

local function is_support_paxel(stack)
	return stack:get_name() == "ctf_mode_classes:support_paxel"
end

-- Keep ctf_mode_classes optional at mod-load time.
-- If its Paxel helpers are unavailable, don't allow Paxel disarming.
local function paxel_is_ready(itemstack)
	return ctf_mode_classes
		and ctf_mode_classes.paxel_is_ready
		and ctf_mode_classes.paxel_is_ready(itemstack)
end

local function start_paxel_cooldown(player, itemstack)
	if ctf_mode_classes and ctf_mode_classes.start_paxel_cooldown then
		return ctf_mode_classes.start_paxel_cooldown(player, itemstack)
	end

	return false
end

local function get_trapchest(pos)
	return trapchest[minetest.hash_node_position(pos)]
end

local function register_trapchest(pos, placer)
    if not placer or not placer:is_player() then
        return
    end

    local team = ctf_teams.get(placer)

    trapchest[minetest.hash_node_position(pos)] = {
        player = placer:get_player_name(),
        team = team,
    }
end

local function remove_trapchest(pos)
	trapchest[minetest.hash_node_position(pos)] = nil
	minetest.remove_node(pos)
end

local function disarm_trapchest(pos, player)
	remove_trapchest(pos)

	hud_events.new(player, {
		quick = true,
		text = "Trap chest disarmed.",
		color = "success",
	})
end

local function play_trapchest_explosion(pos)
	minetest.add_particlespawner({
		amount = 20,
		time = 0.5,
		minpos = vector.subtract(pos, 3),
		maxpos = vector.add(pos, 3),
		minvel = {x = 0, y = 5, z = 0},
		maxvel = {x = 0, y = 7, z = 0},
		minacc = {x = 0, y = 1, z = 0},
		maxacc = {x = 0, y = 1, z = 0},
		minexptime = 0.3,
		maxexptime = 0.6,
		minsize = 7,
		maxsize = 10,
		collisiondetection = true,
		collision_removal = false,
		vertical = false,
		texture = "grenades_smoke.png",
	})

	minetest.add_particle({
		pos = pos,
		velocity = {x = 0, y = 0, z = 0},
		acceleration = {x = 0, y = 0, z = 0},
		expirationtime = 0.3,
		size = 15,
		collisiondetection = false,
		collision_removal = false,
		object_collision = false,
		vertical = false,
		texture = "grenades_boom.png",
		glow = 10,
	})

	minetest.sound_play("grenades_explode", {
		pos = pos,
		gain = 1.0,
		max_hear_distance = 64,
	})
end

local function damage_trap_opener(player, trap)
    local old_hp = player:get_hp()

    -- A non-lethal player-placed trap hit starts the normal CTF combat timer.
    if old_hp > TRAP_DAMAGE and trap and trap.player
            and trap.player ~= player:get_player_name() then
        ctf_combat_mode.add_hitter(
            player,
            trap.player,
            "ctf_kill_list_trapchest.png",
            15
        )
    end

    player:set_hp(old_hp - TRAP_DAMAGE, {
        type = "set_hp",
        reason = "ctf_trapchest",
        trap_player = trap and trap.player or nil,
    })
end

local trap_def = {
	description = "Trap Chest",
	light_source = 2,

	on_construct = function(pos)
		local meta = minetest.get_meta(pos)
		meta:set_string("infotext", "Treasure Chest")
	end,

	-- Closed-chest texture layout.
	tiles = {
	"default_chest_top.png",
	"default_chest_top.png",
	"default_chest_side.png",
	"default_chest_side.png",
	"default_chest_side.png",
	"default_chest_front.png",
},

	paramtype2 = "facedir",
	legacy_facedir_simple = true,
	is_ground_content = false,

	groups = {
		immortal = 1,
	},

	sounds = default.node_sound_wood_defaults(),

	-- Remember the placer and their team for player-placed trap chests.
	after_place_node = function(pos, placer)
		register_trapchest(pos, placer)
	end,

on_rightclick = function(pos, node, clicker, itemstack)
    if not clicker or not clicker:is_player() then
        return itemstack
    end

    local trap = get_trapchest(pos)

    -- If the placer is offline or has changed teams, treat it as map-generated.
    local active_trap = trap

    if trap and trap.player and trap.team then
        local placer = minetest.get_player_by_name(trap.player)

        if not placer or ctf_teams.get(placer) ~= trap.team then
            active_trap = nil
        end
    end

    -- Active player-placed trap.
    if active_trap and active_trap.team then
        local opener_team = ctf_teams.get(clicker)

        -- Teammates cannot trigger the trap.
        if opener_team == active_trap.team then
            if is_support_paxel(itemstack) then
                if not paxel_is_ready(itemstack) then
                    return itemstack
                end

                remove_trapchest(pos)
                minetest.add_item(pos, "ctf_trapchest:trapchest")

                start_paxel_cooldown(clicker, itemstack)
                return itemstack
            end

            hud_events.new(clicker, {
                quick = true,
                text = "This is a trap chest!",
                color = "warning",
            })

            return itemstack
        end

        -- Enemies can disarm the trap with a ready Support Paxel.
        if is_support_paxel(itemstack) and paxel_is_ready(itemstack) then
            disarm_trapchest(pos, clicker)
            start_paxel_cooldown(clicker, itemstack)
            return itemstack
        end
    else
        -- Map-generated traps, including invalidated player-placed traps.
        -- Any player with a ready Support Paxel can disarm them.
        if is_support_paxel(itemstack) and paxel_is_ready(itemstack) then
            disarm_trapchest(pos, clicker)
            start_paxel_cooldown(clicker, itemstack)
            return itemstack
        end
    end

    -- Anyone opening an armed trap without a usable Paxel triggers it.
    remove_trapchest(pos)
    play_trapchest_explosion(pos)
    damage_trap_opener(clicker, active_trap)

    return itemstack
end,

}


minetest.register_node("ctf_trapchest:trapchest", trap_def)

if ctf_api and ctf_api.register_on_match_end then
	ctf_api.register_on_match_end(function()
		trapchest = {}
	end)
end
