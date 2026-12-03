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

    Rolling hitbox history for lag-compensated claim validation: samples are copied per tick into a fixed ring and a claim time is answered by interpolating between the bracketing samples.
]]

local Types = require(script.Parent.Parent.Types)

export type HitHistory = {
	record: (t: number, records: { Types.HitboxRecord }) -> (),
	gapAt: (id: number, t: number, px: number, py: number, pz: number) -> (number?, number, number, number),
}

local HitHistoryModule = {}

local RING = 64
local STRIDE = 7
local MAX_SPAN = 0.25

function HitHistoryModule.new(windowSec: number): HitHistory
	local ring = math.max(RING, math.ceil(windowSec * 240) + 2)
	local lerped: { number } = table.create(STRIDE, 0)
	local emptyNumbers: { number } = {}
	local times: { number } = table.create(ring, 0)
	local counts: { number } = table.create(ring, 0)
	local slotIndex: { { [number]: number } } = table.create(ring) :: any
	local data: { { number } } = table.create(ring, emptyNumbers)
	for i = 1, ring do
		slotIndex[i] = {}
		data[i] = {}
	end
	local head = 0
	local size = 0

	local function slotOf(k: number): number
		return (head - 1 - k) % ring + 1
	end

	local function record(t: number, records: { Types.HitboxRecord }): ()
		head = head % ring + 1
		if size < ring then
			size += 1
		end
		local n = #records
		local sid = slotIndex[head]
		table.clear(sid)
		local sd = data[head]
		times[head] = t
		counts[head] = n
		for i = 1, n do
			local rec = records[i]
			local c = rec.center
			local e = if rec.kind == "Capsule" then rec.axisEnd else c
			local o = (i - 1) * STRIDE
			sid[rec.id] = i
			sd[o + 1] = c.x
			sd[o + 2] = c.y
			sd[o + 3] = c.z
			sd[o + 4] = e.x
			sd[o + 5] = e.y
			sd[o + 6] = e.z
			sd[o + 7] = rec.radius
		end
		while size > 2 and times[slotOf(size - 2)] <= t - windowSec do
			size -= 1
		end
	end

	local function gapAt(id: number, t: number, px: number, py: number, pz: number): (number?, number, number, number)
		local k = 0
		while k < size and times[slotOf(k)] > t do
			k += 1
		end
		if k == size then
			return nil, 0, 0, 0
		end

		if k == 0 and t - times[slotOf(0)] > MAX_SPAN then
			return nil, 0, 0, 0
		end

		local lo = slotOf(k)
		local loIdx = slotIndex[lo][id]
		if loIdx == nil then
			return nil, 0, 0, 0
		end
		local loOff = (loIdx - 1) * STRIDE

		local d0 = data[lo]
		local hiOff = -1
		local hi = 0
		if k > 0 then
			hi = slotOf(k - 1)
			local hiIdx = slotIndex[hi][id]
			if hiIdx == nil then
				return nil, 0, 0, 0
			end
			hiOff = (hiIdx - 1) * STRIDE
		end

		if hiOff >= 0 then
			local span = times[hi] - times[lo]
			if span > MAX_SPAN then
				return nil, 0, 0, 0
			end
			local a = if span > 0 then (t - times[lo]) / span else 0
			local d1 = data[hi]
			for f = 1, STRIDE do
				local v0 = d0[loOff + f]
				lerped[f] = v0 + (d1[hiOff + f] - v0) * a
			end
		else
			for f = 1, STRIDE do
				lerped[f] = d0[loOff + f]
			end
		end

		local ax, ay, az = lerped[1], lerped[2], lerped[3]
		local abx, aby, abz = lerped[4] - ax, lerped[5] - ay, lerped[6] - az
		local apx, apy, apz = px - ax, py - ay, pz - az
		local len2 = abx * abx + aby * aby + abz * abz
		local s = if len2 > 1e-12 then math.clamp((apx * abx + apy * aby + apz * abz) / len2, 0, 1) else 0
		local dx, dy, dz = apx - abx * s, apy - aby * s, apz - abz * s
		local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
		if dist > 1e-9 then
			return dist - lerped[7], dx / dist, dy / dist, dz / dist
		end
		return -lerped[7], 0, 1, 0
	end

	return {
		record = record,
		gapAt = gapAt,
	}
end

return HitHistoryModule