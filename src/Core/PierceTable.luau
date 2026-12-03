--!strict
--!native
--[[
 crimoFD 2026 presents...

    Data-driven penetration costs for BallisticCast

    A piercing projectile spends integer budget units from pierceCap on every hit it passes through. The cost of a
    hit is resolved in this order: defaultCost; for hitbox targets byTarget[targetId], else hitboxCost; byMaterial
    for world hits by Enum.Material; byTag for world hits whose instance carries a tag (the highest matching tag
    cost wins); finally the optional resolver, which may return a number to override the table or nil to keep it.
    A cost above 0 is rounded up to an integer. A cost of 0 or less is a free pass: it spends no budget and passes
    even with an empty budget. A hit whose cost exceeds the remaining budget stops the projectile, so a cost of
    math.huge marks a surface as impenetrable.

    The tables are plain data. ParallelPool compares a snapshot every tick and mirrors any change to each Actor with
    its next step message, so serial and parallel paths always spend the same costs.

    A resolver assigned directly as a function only runs in the context that assigned it. To run the same resolver
    on the actor path, register a ModuleScript that returns the function with setResolverModule: the snapshot carries
    the module reference, and every Actor requires its own copy. Such a resolver must be pure, since it runs in the
    parallel phase and must not touch main-thread state.
]]

export type Resolver = (hitKind: string, targetId: number, instance: Instance?, material: Enum.Material?) -> number?

export type Snapshot = {
	defaultCost: number,
	hitboxCost: number,
	byTarget: { [number]: number },
	byTag: { [string]: number },
	byMaterial: { [string]: number },
	resolverModule: ModuleScript?,
}

export type PierceTable = {
	defaultCost: number,
	hitboxCost: number,
	byTarget: { [number]: number },
	byTag: { [string]: number },
	byMaterial: { [Enum.Material]: number },
	resolver: Resolver?,
	resolverModule: ModuleScript?,
	setResolverModule: (module: ModuleScript?) -> (),
	cost: (hitKind: string, targetId: number, instance: Instance?, material: Enum.Material?) -> number,
	snapshot: () -> Snapshot,
	equal: (a: Snapshot, b: Snapshot) -> boolean,
	apply: (snap: Snapshot) -> (),
}

local materialByName: { [string]: Enum.Material } = {}
for _, item in Enum.Material:GetEnumItems() do
	materialByName[item.Name] = item
end

local PierceTable: PierceTable = {
	defaultCost = 1,
	hitboxCost = 1,
	byTarget = {},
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
	resolverModule = nil,
	setResolverModule = nil :: any,
	cost = nil :: any,
	snapshot = nil :: any,
	equal = nil :: any,
	apply = nil :: any,
}

PierceTable.setResolverModule = function(module: ModuleScript?): ()
	local resolver: any = if module ~= nil then (require :: any)(module) else nil
	PierceTable.resolverModule = module
	PierceTable.resolver = resolver
end

PierceTable.cost = function(hitKind: string, targetId: number, instance: Instance?, material: Enum.Material?): number
	local cost = PierceTable.defaultCost
	if hitKind == "Hitbox" then
		cost = PierceTable.byTarget[targetId] or PierceTable.hitboxCost
	else
		if material ~= nil then
			local materialCost = PierceTable.byMaterial[material]
			if materialCost ~= nil then
				cost = materialCost
			end
		end
		if instance ~= nil then
			local tagCost: number? = nil
			for tag, value in pairs(PierceTable.byTag) do
				if (tagCost == nil or value > tagCost) and instance:HasTag(tag) then
					tagCost = value
				end
			end
			if tagCost ~= nil then
				cost = tagCost
			end
		end
	end

	local resolver = PierceTable.resolver
	if resolver ~= nil then
		local ok, override = pcall(resolver, hitKind, targetId, instance, material)
		if ok and override ~= nil then
			cost = override
		end
	end

	if cost ~= cost then
		return 1
	end
	if cost <= 0 then
		return 0
	end
	return math.ceil(cost)
end

PierceTable.snapshot = function(): Snapshot
	local byMaterial: { [string]: number } = {}
	for material, value in pairs(PierceTable.byMaterial) do
		byMaterial[material.Name] = value
	end
	local byTag: { [string]: number } = {}
	for tag, value in pairs(PierceTable.byTag) do
		byTag[tag] = value
	end
	local byTarget: { [number]: number } = {}
	for id, value in pairs(PierceTable.byTarget) do
		byTarget[id] = value
	end
	return {
		defaultCost = PierceTable.defaultCost,
		hitboxCost = PierceTable.hitboxCost,
		byTarget = byTarget,
		byTag = byTag,
		byMaterial = byMaterial,
		resolverModule = PierceTable.resolverModule,
	}
end

local function sameMap<K>(a: { [K]: number }, b: { [K]: number }): boolean
	for key, value in pairs(a) do
		if b[key] ~= value then
			return false
		end
	end
	for key in pairs(b) do
		if a[key] == nil then
			return false
		end
	end
	return true
end

PierceTable.equal = function(a: Snapshot, b: Snapshot): boolean
	return a.defaultCost == b.defaultCost
		and a.hitboxCost == b.hitboxCost
		and a.resolverModule == b.resolverModule
		and sameMap(a.byTarget, b.byTarget)
		and sameMap(a.byTag, b.byTag)
		and sameMap(a.byMaterial, b.byMaterial)
end

PierceTable.apply = function(snap: Snapshot): ()
	PierceTable.defaultCost = snap.defaultCost
	PierceTable.hitboxCost = snap.hitboxCost
	table.clear(PierceTable.byTarget)
	for id, value in pairs(snap.byTarget) do
		PierceTable.byTarget[id] = value
	end
	if snap.resolverModule ~= PierceTable.resolverModule then
		local ok, err = pcall(function()
			PierceTable.setResolverModule(snap.resolverModule)
		end)
		if not ok then
			PierceTable.resolverModule = nil
			PierceTable.resolver = nil
			warn("PierceTable: resolver module failed to load on actor:", err)
		end
	end
	table.clear(PierceTable.byTag)
	for tag, value in pairs(snap.byTag) do
		PierceTable.byTag[tag] = value
	end
	table.clear(PierceTable.byMaterial)
	for name, value in pairs(snap.byMaterial) do
		local material = materialByName[name]
		if material ~= nil then
			PierceTable.byMaterial[material] = value
		end
	end
end

return PierceTable