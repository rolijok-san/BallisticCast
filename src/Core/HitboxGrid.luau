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

    3D spatial hash grid for sphere and capsule hitboxes with per-tick deduplication

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local Types = require(script.Parent.Parent.Types)

export type HitboxGrid = {
	cellSize: number,
	invCellSize: number,
	records: { [number]: Types.HitboxRecord },
	cells: { [number]: { Types.HitboxRecord } },
	tickId: number,
	clear: () -> (),
	beginTick: (newTickId: number, sweepDt: number) -> (),
	upsert: (record: Types.HitboxRecord) -> (),
	remove: (id: number) -> (),
	rebuild: (sweepDt: number) -> (),
	querySegment: (
		ax: number,
		ay: number,
		az: number,
		bx: number,
		by: number,
		bz: number,
		padding: number,
		outList: { Types.HitboxRecord }
	) -> number,
}

local HitboxGridModule = {}

local PRIME_X = 73856093
local PRIME_Y = 19349663
local PRIME_Z = 83492791

local function hashCell(ix: number, iy: number, iz: number): number
	return bit32.bxor(
		bit32.bxor(ix * PRIME_X, iy * PRIME_Y),
		iz * PRIME_Z
	)
end

function HitboxGridModule.new(cellSize: number): HitboxGrid
	local size = if cellSize > 0 then cellSize else 16
	local invSize = 1 / size

	local self: HitboxGrid = {
		cellSize = size,
		invCellSize = invSize,
		records = {},
		cells = {},
		tickId = 0,
		clear = nil :: any,
		beginTick = nil :: any,
		upsert = nil :: any,
		remove = nil :: any,
		rebuild = nil :: any,
		querySegment = nil :: any,
	}

	local usedKeys: { number } = {}
	local usedCount = 0
	local freeBuckets: { { Types.HitboxRecord } } = {}
	local freeCount = 0

	local function recycleBuckets(): ()
		local cellsMap = self.cells
		for i = 1, usedCount do
			local key = usedKeys[i]
			local bucket = cellsMap[key]
			if bucket ~= nil then
				table.clear(bucket)
				freeCount += 1
				freeBuckets[freeCount] = bucket
				cellsMap[key] = nil
			end
		end
		usedCount = 0
	end

	local function insertIntoCell(ix: number, iy: number, iz: number, rec: Types.HitboxRecord): ()
		local key = hashCell(ix, iy, iz)
		local cellsMap = self.cells
		local bucket = cellsMap[key]
		if bucket == nil then
			if freeCount > 0 then
				bucket = freeBuckets[freeCount]
				freeBuckets[freeCount] = nil
				freeCount -= 1
			else
				bucket = {}
			end
			cellsMap[key] = bucket
			usedCount += 1
			usedKeys[usedCount] = key
		end
		bucket[#bucket + 1] = rec
	end

	local function insertRecordBounds(rec: Types.HitboxRecord, pad: number, sweepDt: number): ()
		local dt = if sweepDt > 0 then sweepDt else 0
		local r = rec.radius + pad
		local cx = rec.center.x
		local cy = rec.center.y
		local cz = rec.center.z
		local svx = rec.velocity.x * dt
		local svy = rec.velocity.y * dt
		local svz = rec.velocity.z * dt
		local minX = math.min(cx, cx + svx) - r
		local minY = math.min(cy, cy + svy) - r
		local minZ = math.min(cz, cz + svz) - r
		local maxX = math.max(cx, cx + svx) + r
		local maxY = math.max(cy, cy + svy) + r
		local maxZ = math.max(cz, cz + svz) + r

		if rec.kind == "Capsule" then
			local axx = rec.axisEnd.x
			local ayy = rec.axisEnd.y
			local azz = rec.axisEnd.z
			local ex = math.min(axx, axx + svx) - r
			local ey = math.min(ayy, ayy + svy) - r
			local ez = math.min(azz, azz + svz) - r
			if ex < minX then minX = ex end
			if ey < minY then minY = ey end
			if ez < minZ then minZ = ez end
			ex = math.max(axx, axx + svx) + r
			ey = math.max(ayy, ayy + svy) + r
			ez = math.max(azz, azz + svz) + r
			if ex > maxX then maxX = ex end
			if ey > maxY then maxY = ey end
			if ez > maxZ then maxZ = ez end
		end

		local inv = self.invCellSize
		local ix0 = math.floor(minX * inv)
		local iy0 = math.floor(minY * inv)
		local iz0 = math.floor(minZ * inv)
		local ix1 = math.floor(maxX * inv)
		local iy1 = math.floor(maxY * inv)
		local iz1 = math.floor(maxZ * inv)

		for ix = ix0, ix1 do
			for iy = iy0, iy1 do
				for iz = iz0, iz1 do
					insertIntoCell(ix, iy, iz, rec)
				end
			end
		end
	end

	self.clear = function(): ()
		recycleBuckets()
		table.clear(self.records)
	end

	self.beginTick = function(newTickId: number, sweepDt: number): ()
		self.tickId = newTickId
		recycleBuckets()
		for _, rec in pairs(self.records) do
			insertRecordBounds(rec, 0, sweepDt)
		end
	end

	self.upsert = function(record: Types.HitboxRecord): ()
		self.records[record.id] = record
	end

	self.remove = function(id: number): ()
		self.records[id] = nil
	end

	self.rebuild = function(sweepDt: number): ()
		recycleBuckets()
		for _, rec in pairs(self.records) do
			insertRecordBounds(rec, 0, sweepDt)
		end
	end

	self.querySegment = function(
		ax: number,
		ay: number,
		az: number,
		bx: number,
		by: number,
		bz: number,
		padding: number,
		outList: { Types.HitboxRecord }
	): number
		table.clear(outList)
		local stamp = self.tickId
		local pad = if padding > 0 then padding else 0

		local minX = (if ax < bx then ax else bx) - pad
		local minY = (if ay < by then ay else by) - pad
		local minZ = (if az < bz then az else bz) - pad
		local maxX = (if ax > bx then ax else bx) + pad
		local maxY = (if ay > by then ay else by) + pad
		local maxZ = (if az > bz then az else bz) + pad

		local inv = self.invCellSize
		local ix0 = math.floor(minX * inv)
		local iy0 = math.floor(minY * inv)
		local iz0 = math.floor(minZ * inv)
		local ix1 = math.floor(maxX * inv)
		local iy1 = math.floor(maxY * inv)
		local iz1 = math.floor(maxZ * inv)

		local cellsMap = self.cells
		local count = 0
		for ix = ix0, ix1 do
			for iy = iy0, iy1 do
				for iz = iz0, iz1 do
					local bucket = cellsMap[hashCell(ix, iy, iz)]
					if bucket ~= nil then
						local bLen = #bucket
						for i = 1, bLen do
							local rec = bucket[i]
							if rec.lastSeenTick ~= stamp then
								rec.lastSeenTick = stamp
								count += 1
								outList[count] = rec
							end
						end
					end
				end
			end
		end

		return count
	end

	return self
end

return HitboxGridModule