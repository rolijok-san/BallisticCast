--!strict
--!native
--[[
 crimoFD 2026 presents...
oooooooooo.        .o.       ooooo        ooooo        ooooo  .oooooo..o ooooooooooooo ooooo   .oooooo.     .oooooo.         .o.        .oooooo..o ooooooooooooo 
`888'   `Y8b      .888.      `888'        `888'        `888' d8P'    `Y8 8'   888   `8 `888'  d8P'  `Y8b   d8P'  `Y8b       .888.      d8P'    `Y8 8'   888   `8 
 888     888     .8"888.      888          888          888  Y88bo.           888       888  888          888              .8"888.     Y88bo.           888      
 888oooo888'    .8' `888.     888          888          888   `"Y8888o.       888       888  888          888             .8' `888.     `"Y8888o.       888      
 888    `88b   .88ooo8888.    888          888          888       `"Y8b      888       888  888          888            .88ooo8888.        `"Y8b      888      
 888    .88P  .8'     `888.   888       o  888       o  888  oo     .d8P      888       888  `88b    ooo  `88b    ooo   .8'     `888.  oo     .d8P      888      
o888bood8P'  o88o     o8888o o888ooooood8 o888ooooood8 o888o 8""88888P'      o888o     o888o  `Y8bood8P'   `Y8bood8P'  o88o     o8888o 8""88888P'      o888o     

    Coarse static world occupancy grid and dynamic world part registry

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]
export type DynamicWorldPart = {
	id: number,
	instance: BasePart,
}

export type StaticBox = {
	minX: number,
	minY: number,
	minZ: number,
	maxX: number,
	maxY: number,
	maxZ: number,
}

export type WorldGrid = {
	cellSize: number,
	invCellSize: number,
	occupiedCells: { [number]: boolean },
	dynamicParts: { [number]: DynamicWorldPart },
	dynamicList: { DynamicWorldPart },
	dynamicInstances: { Instance },
	dynamicSet: { [Instance]: boolean },
	version: number,
	markStaticBounds: (minPos: vector, maxPos: vector, padding: number?) -> number,
	unmarkStaticBounds: (id: number) -> (),
	markStaticPart: (part: BasePart, padding: number?) -> (),
	unmarkStaticPart: (part: BasePart) -> (),
	getStaticBounds: () -> { StaticBox },
	clearStatic: () -> (),
	isStaticOccupiedSegment: (
		ax: number,
		ay: number,
		az: number,
		bx: number,
		by: number,
		bz: number,
		padding: number?
	) -> boolean,
	registerDynamicPart: (id: number, part: BasePart) -> (),
	unregisterDynamicPart: (id: number) -> (),
	getDynamicParts: () -> { DynamicWorldPart },
	getDynamicExclude: () -> { Instance },
	isDynamicInstance: (inst: Instance) -> boolean,
}

type StaticEntry = {
	box: StaticBox,
	keys: { number },
}

local WorldGridModule = {}

local PRIME_X = 73856093
local PRIME_Y = 19349663
local PRIME_Z = 83492791

local function hashCell(ix: number, iy: number, iz: number): number
	return bit32.bxor(
		bit32.bxor(ix * PRIME_X, iy * PRIME_Y),
		iz * PRIME_Z
	)
end

function WorldGridModule.new(cellSize: number): WorldGrid
	local size = if cellSize > 0 then cellSize else 32
	local invSize = 1 / size

	local self: WorldGrid = {
		cellSize = size,
		invCellSize = invSize,
		occupiedCells = {},
		dynamicParts = {},
		dynamicList = {},
		dynamicInstances = {},
		dynamicSet = {},
		version = 0,
		markStaticBounds = nil :: any,
		unmarkStaticBounds = nil :: any,
		markStaticPart = nil :: any,
		unmarkStaticPart = nil :: any,
		getStaticBounds = nil :: any,
		clearStatic = nil :: any,
		isStaticOccupiedSegment = nil :: any,
		registerDynamicPart = nil :: any,
		unregisterDynamicPart = nil :: any,
		getDynamicParts = nil :: any,
		getDynamicExclude = nil :: any,
		isDynamicInstance = nil :: any,
	}

	local cellCounts: { [number]: number } = {}
	local boundsEntries: { [number]: StaticEntry } = {}
	local nextBoundsId = 0
	local partEntries: { [BasePart]: StaticEntry } = {}
	local partConnections: { [BasePart]: RBXScriptConnection } = {}
	local destroyingConnections: { [number]: RBXScriptConnection } = {}

	local dynamicDirty = false

	local function invalidateDynamic(): ()
		self.version += 1
		dynamicDirty = true
	end

	local function flushDynamic(): ()
		if not dynamicDirty then
			return
		end
		dynamicDirty = false
		table.clear(self.dynamicList)
		table.clear(self.dynamicInstances)
		table.clear(self.dynamicSet)
		for _, entry in pairs(self.dynamicParts) do
			table.insert(self.dynamicList, entry)
			table.insert(self.dynamicInstances, entry.instance)
			self.dynamicSet[entry.instance] = true
		end
	end

	local function occupy(minPos: vector, maxPos: vector, padding: number?): StaticEntry
		self.version += 1
		local pad = if padding ~= nil and padding > 0 then padding else 0
		local box: StaticBox = {
			minX = minPos.x - pad,
			minY = minPos.y - pad,
			minZ = minPos.z - pad,
			maxX = maxPos.x + pad,
			maxY = maxPos.y + pad,
			maxZ = maxPos.z + pad,
		}
		local inv = self.invCellSize
		local keys: { number } = {}
		local occupied = self.occupiedCells
		for ix = math.floor(box.minX * inv), math.floor(box.maxX * inv) do
			for iy = math.floor(box.minY * inv), math.floor(box.maxY * inv) do
				for iz = math.floor(box.minZ * inv), math.floor(box.maxZ * inv) do
					local key = hashCell(ix, iy, iz)
					keys[#keys + 1] = key
					cellCounts[key] = (cellCounts[key] or 0) + 1
					occupied[key] = true
				end
			end
		end
		return { box = box, keys = keys }
	end

	local function release(entry: StaticEntry): ()
		self.version += 1
		for _, key in entry.keys do
			local remaining = cellCounts[key] - 1
			if remaining > 0 then
				cellCounts[key] = remaining
			else
				cellCounts[key] = nil
				self.occupiedCells[key] = nil
			end
		end
	end

	self.markStaticBounds = function(minPos: vector, maxPos: vector, padding: number?): number
		nextBoundsId += 1
		boundsEntries[nextBoundsId] = occupy(minPos, maxPos, padding)
		return nextBoundsId
	end

	self.unmarkStaticBounds = function(id: number): ()
		local entry = boundsEntries[id]
		if entry ~= nil then
			boundsEntries[id] = nil
			release(entry)
		end
	end

	self.unmarkStaticPart = function(part: BasePart): ()
		local connection: RBXScriptConnection? = partConnections[part]
		if connection ~= nil then
			connection:Disconnect()
			partConnections[part] = nil
		end
		local entry = partEntries[part]
		if entry ~= nil then
			partEntries[part] = nil
			release(entry)
		end
	end

	self.markStaticPart = function(part: BasePart, padding: number?): ()
		local cf = part.CFrame
		local half = part.Size * 0.5
		local pos = cf.Position
		local _, _, _, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()

		local extX = math.abs(r00) * half.X + math.abs(r01) * half.Y + math.abs(r02) * half.Z
		local extY = math.abs(r10) * half.X + math.abs(r11) * half.Y + math.abs(r12) * half.Z
		local extZ = math.abs(r20) * half.X + math.abs(r21) * half.Y + math.abs(r22) * half.Z

		self.unmarkStaticPart(part)
		partEntries[part] = occupy(
			vector.create(pos.X - extX, pos.Y - extY, pos.Z - extZ),
			vector.create(pos.X + extX, pos.Y + extY, pos.Z + extZ),
			padding
		)
		partConnections[part] = part.Destroying:Connect(function()
			self.unmarkStaticPart(part)
		end)
	end

	self.getStaticBounds = function(): { StaticBox }
		local boxes: { StaticBox } = {}
		for _, entry in pairs(boundsEntries) do
			boxes[#boxes + 1] = entry.box
		end
		for _, entry in pairs(partEntries) do
			boxes[#boxes + 1] = entry.box
		end
		return boxes
	end

	self.clearStatic = function(): ()
		self.version += 1
		table.clear(self.occupiedCells)
		table.clear(cellCounts)
		table.clear(boundsEntries)
		table.clear(partEntries)
		for _, connection in pairs(partConnections) do
			connection:Disconnect()
		end
		table.clear(partConnections)
	end

	self.isStaticOccupiedSegment = function(
		ax: number,
		ay: number,
		az: number,
		bx: number,
		by: number,
		bz: number,
		padding: number?
	): boolean
		local pad = if padding ~= nil and padding > 0 then padding else 0
		local minX = (if ax < bx then ax else bx) - pad
		local minY = (if ay < by then ay else by) - pad
		local minZ = (if az < bz then az else bz) - pad
		local maxX = (if ax > bx then ax else bx) + pad
		local maxY = (if ay > by then ay else by) + pad
		local maxZ = (if az > bz then az else bz) + pad

		local inv = self.invCellSize
		local size = self.cellSize
		local ix0 = math.floor(minX * inv)
		local iy0 = math.floor(minY * inv)
		local iz0 = math.floor(minZ * inv)
		local ix1 = math.floor(maxX * inv)
		local iy1 = math.floor(maxY * inv)
		local iz1 = math.floor(maxZ * inv)

		local occupied = self.occupiedCells

		local r = 1 + math.ceil(pad * inv)
		local dilaSpan = 2 * r + 1
		local dilaCost = dilaSpan * dilaSpan * dilaSpan

		local spanX = ix1 - ix0 + 1
		local spanY = iy1 - iy0 + 1
		local spanZ = iz1 - iz0 + 1

		if spanX * spanY * spanZ <= dilaCost then
			for ix = ix0, ix1 do
				for iy = iy0, iy1 do
					for iz = iz0, iz1 do
						if occupied[hashCell(ix, iy, iz)] == true then
							return true
						end
					end
				end
			end

			return false
		end

		local dx = bx - ax
		local dy = by - ay
		local dz = bz - az

		local ix = math.floor(ax * inv)
		local iy = math.floor(ay * inv)
		local iz = math.floor(az * inv)

		local stepX = 0
		local stepY = 0
		local stepZ = 0
		local tDeltaX = math.huge
		local tDeltaY = math.huge
		local tDeltaZ = math.huge
		local tMaxX = math.huge
		local tMaxY = math.huge
		local tMaxZ = math.huge

		if dx > 0 then
			stepX = 1
			tDeltaX = size / dx
			tMaxX = ((ix + 1) * size - ax) / dx
		elseif dx < 0 then
			stepX = -1
			tDeltaX = size / -dx
			tMaxX = (ix * size - ax) / dx
		end
		if dy > 0 then
			stepY = 1
			tDeltaY = size / dy
			tMaxY = ((iy + 1) * size - ay) / dy
		elseif dy < 0 then
			stepY = -1
			tDeltaY = size / -dy
			tMaxY = (iy * size - ay) / dy
		end
		if dz > 0 then
			stepZ = 1
			tDeltaZ = size / dz
			tMaxZ = ((iz + 1) * size - az) / dz
		elseif dz < 0 then
			stepZ = -1
			tDeltaZ = size / -dz
			tMaxZ = (iz * size - az) / dz
		end

		while true do
			local cx0 = ix - r
			local cy0 = iy - r
			local cz0 = iz - r
			local cx1 = ix + r
			local cy1 = iy + r
			local cz1 = iz + r

			for cx = cx0, cx1 do
				for cy = cy0, cy1 do
					for cz = cz0, cz1 do
						if occupied[hashCell(cx, cy, cz)] == true then
							return true
						end
					end
				end
			end

			if tMaxX < tMaxY then
				if tMaxX < tMaxZ then
					if tMaxX > 1 then
						return false
					end
					ix += stepX
					tMaxX += tDeltaX
				elseif tMaxZ > 1 then
					return false
				else
					iz += stepZ
					tMaxZ += tDeltaZ
				end
			elseif tMaxY < tMaxZ then
				if tMaxY > 1 then
					return false
				end
				iy += stepY
				tMaxY += tDeltaY
			elseif tMaxZ > 1 then
				return false
			else
				iz += stepZ
				tMaxZ += tDeltaZ
			end
		end

		return false
	end

	local function disconnectDestroying(id: number): ()
		local connection: RBXScriptConnection? = destroyingConnections[id]
		if connection ~= nil then
			connection:Disconnect()
			destroyingConnections[id] = nil
		end
	end

	self.unregisterDynamicPart = function(id: number): ()
		disconnectDestroying(id)
		if self.dynamicParts[id] ~= nil then
			self.dynamicParts[id] = nil
			invalidateDynamic()
		end
	end

	self.registerDynamicPart = function(id: number, part: BasePart): ()
		disconnectDestroying(id)
		self.dynamicParts[id] = {
			id = id,
			instance = part,
		}
		destroyingConnections[id] = part.Destroying:Connect(function()
			local entry = self.dynamicParts[id]
			if entry ~= nil and entry.instance == part then
				self.unregisterDynamicPart(id)
			end
		end)
		invalidateDynamic()
	end

	self.getDynamicParts = function(): { DynamicWorldPart }
		flushDynamic()
		return self.dynamicList
	end

	self.getDynamicExclude = function(): { Instance }
		flushDynamic()
		return self.dynamicInstances
	end

	self.isDynamicInstance = function(inst: Instance): boolean
		flushDynamic()
		return self.dynamicSet[inst] == true
	end

	return self
end

return WorldGridModule