--!strict
--!native
--[[
 crimoFD 2026 presents...

    Data-driven penetration costs for BallisticCast

    A piercing projectile spends integer budget units from pierceCap on every hit it passes through. The cost of a
    hit is resolved in this order: defaultCost; hitboxCost for hitbox targets; byMaterial for world hits by
    Enum.Material; byTag for world hits whose instance carries a tag (the highest matching tag cost wins); finally
    the optional resolver, which may return a number to override the table or nil to keep it. Costs are rounded up
    to an integer of at least 1, and a hit whose cost exceeds the remaining budget stops the projectile, so a cost
    of math.huge marks a surface as impenetrable.

    The tables are plain data and are read on every context that evaluates collisions, including parallel actors;
    mutate them identically wherever they are loaded. The resolver is a function and only runs in the context that
    assigned it, which makes it suitable for special cases on the main thread rather than for the actor path.
]]

export type Resolver = (hitKind: string, targetId: number, instance: Instance?, material: Enum.Material?) -> number?

export type PierceTable = {
	defaultCost: number,
	hitboxCost: number,
	byTag: { [string]: number },
	byMaterial: { [Enum.Material]: number },
	resolver: Resolver?,
	cost: (hitKind: string, targetId: number, instance: Instance?, material: Enum.Material?) -> number,
}

local PierceTable: PierceTable = {
	defaultCost = 1,
	hitboxCost = 1,
	byTag = {
		Armor = 4,
	},
	byMaterial = {
		[Enum.Material.Concrete] = 2,
		[Enum.Material.Brick] = 2,
		[Enum.Material.Slate] = 2,
		[Enum.Material.Granite] = 3,
		[Enum.Material.Marble] = 3,
		[Enum.Material.Metal] = 3,
		[Enum.Material.CorrodedMetal] = 3,
		[Enum.Material.DiamondPlate] = 4,
	},
	resolver = nil,
	cost = nil :: any,
}

PierceTable.cost = function(hitKind: string, targetId: number, instance: Instance?, material: Enum.Material?): number
	local cost = PierceTable.defaultCost
	if hitKind == "Hitbox" then
		cost = PierceTable.hitboxCost
	else
		if material ~= nil then
			local materialCost = PierceTable.byMaterial[material]
			if materialCost ~= nil then
				cost = materialCost
			end
		end
		if instance ~= nil then
			local tagCost = 0
			for tag, value in pairs(PierceTable.byTag) do
				if value > tagCost and instance:HasTag(tag) then
					tagCost = value
				end
			end
			if tagCost > 0 then
				cost = tagCost
			end
		end
	end

	local resolver = PierceTable.resolver
	if resolver ~= nil then
		local override = resolver(hitKind, targetId, instance, material)
		if override ~= nil then
			cost = override
		end
	end

	if cost ~= cost or cost < 1 then
		return 1
	end
	return math.ceil(cost)
end

return PierceTable
