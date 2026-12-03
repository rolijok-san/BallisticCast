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

export type WorldGrid = {
	cellSize: number,
	invCellSize: number,
	occupiedCells: { [number]: boolean },
	dynamicParts: { [number]: DynamicWorldPart },
	dynamicList: { DynamicWorldPart },
	dynamicInstances: { Instance },
	dynamicSet: { [Instance]: boolean },
	version: number,
	markStaticBounds: (minPos: vector, maxPos: vector, padding: number?) -> (),
	markStaticPart: (part: BasePart, padding: number?) -> (),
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
		markStaticPart = nil :: any,
		clearStatic = nil :: any,
		isStaticOccupiedSegment = nil :: any,
		registerDynamicPart = nil :: any,
		unregisterDynamicPart = nil :: any,
		getDynamicParts = nil :: any,
		getDynamicExclude = nil :: any,
		isDynamicInstance = nil :: any,
	}

	local function rebuildDynamicList(): ()
		self.version += 1
		table.clear(self.dynamicList)
		table.clear(self.dynamicInstances)
		table.clear(self.dynamicSet)
		for _, entry in pairs(self.dynamicParts) do
			table.insert(self.dynamicList, entry)
			table.insert(self.dynamicInstances, entry.instance)
			self.dynamicSet[entry.instance] = true
		end
	end

	self.markStaticBounds = function(minPos: vector, maxPos: vector, padding: number?): ()
		self.version += 1
		local pad = if padding ~= nil and padding > 0 then padding else 0
		local inv = self.invCellSize
		local ix0 = math.floor((minPos.x - pad) * inv)
		local iy0 = math.floor((minPos.y - pad) * inv)
		local iz0 = math.floor((minPos.z - pad) * inv)
		local ix1 = math.floor((maxPos.x + pad) * inv)
		local iy1 = math.floor((maxPos.y + pad) * inv)
		local iz1 = math.floor((maxPos.z + pad) * inv)

		local occupied = self.occupiedCells
		for ix = ix0, ix1 do
			for iy = iy0, iy1 do
				for iz = iz0, iz1 do
					occupied[hashCell(ix, iy, iz)] = true
				end
			end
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

		self.markStaticBounds(
			vector.create(pos.X - extX, pos.Y - extY, pos.Z - extZ),
			vector.create(pos.X + extX, pos.Y + extY, pos.Z + extZ),
			padding
		)
	end

	self.clearStatic = function(): ()
		self.version += 1
		table.clear(self.occupiedCells)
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

		-- Dilation radius: any cell whose box lies within `pad` of the
		-- segment is within Chebyshev distance 1 + ceil(pad / cellSize) of
		-- some cell the segment passes through, so the dilated DDA visit
		-- set below is a superset of the padded-segment cell set.
		local r = 1 + math.ceil(pad * inv)
		local dilaSpan = 2 * r + 1
		local dilaCost = dilaSpan * dilaSpan * dilaSpan

		local spanX = ix1 - ix0 + 1
		local spanY = iy1 - iy0 + 1
		local spanZ = iz1 - iz0 + 1

		if spanX * spanY * spanZ <= dilaCost then
			-- Small bounding box (the common substep case): a direct AABB
			-- scan is cheaper than even a single dilated DDA step.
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

		-- Long segment: Amanatides & Woo grid traversal (DDA) from a to b,
		-- checking the dilated neighborhood of each visited cell. Caps the
		-- cost at O(cells crossed) instead of O(cells in the bounding box),
		-- which the AABB scan above cannot do for long diagonal casts.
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
			-- Check the dilated neighborhood of the current cell.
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

			-- Advance along the axis with the nearest boundary crossing.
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

	self.registerDynamicPart = function(id: number, part: BasePart): ()
		self.dynamicParts[id] = {
			id = id,
			instance = part,
		}
		rebuildDynamicList()
	end

	self.unregisterDynamicPart = function(id: number): ()
		if self.dynamicParts[id] ~= nil then
			self.dynamicParts[id] = nil
			rebuildDynamicList()
		end
	end

	self.getDynamicParts = function(): { DynamicWorldPart }
		return self.dynamicList
	end

	-- Instances the static cast must exclude. Rebuilt only when the dynamic registry changes.
	self.getDynamicExclude = function(): { Instance }
		return self.dynamicInstances
	end

	self.isDynamicInstance = function(inst: Instance): boolean
		return self.dynamicSet[inst] == true
	end

	return self
end

return WorldGridModule