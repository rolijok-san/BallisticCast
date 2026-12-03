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

    SoA buffer entityStore, dense active set, generational handles, and ID mapping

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

export type EntityStore = {
	capacity: number,
	activeCount: number,
	allocFailures: number,
	denseActive: buffer,
	slotToDense: buffer,
	gen: buffer,
	lastHitTarget: buffer,
	flags: buffer,
	pos0X: buffer,
	pos0Y: buffer,
	pos0Z: buffer,
	vel0X: buffer,
	vel0Y: buffer,
	vel0Z: buffer,
	t0: buffer,
	tEnd: buffer,
	drag: buffer,
	gravX: buffer,
	gravY: buffer,
	gravZ: buffer,
	castShapes: { [number]: any },
	castSizes: { [number]: vector },
	localToServerId: { [number]: number },
	serverToSlot: { [number]: number },
	freeSlots: buffer,
	freeCount: number,
	alloc: () -> (number?, number?),
	free: (slot: number, expectedGen: number) -> boolean,
	isAlive: (slot: number, expectedGen: number) -> boolean,
	kill: (slot: number, expectedGen: number) -> boolean,
	writeState: (
		slot: number,
		pos0X: number,
		pos0Y: number,
		pos0Z: number,
		vel0X: number,
		vel0Y: number,
		vel0Z: number,
		t0: number,
		tEnd: number,
		drag: number,
		gravX: number,
		gravY: number,
		gravZ: number,
		flags: number,
		expectedGen: number
	) -> (),
	bindLocalToServer: (localId: number, serverId: number) -> (),
	resolveServerId: (idOrLocal: number) -> number,
	bindServerSlot: (serverId: number, slot: number) -> (),
	unbindServerSlot: (serverId: number) -> (),
}

local EntityStoreModule = {}

local function isValidSlot(slot: number, capacity: number): boolean
	return slot == slot and slot >= 0 and slot < capacity and slot % 1 == 0
end

function EntityStoreModule.new(capacity: number): EntityStore
	assert(capacity > 0 and capacity % 1 == 0, "capacity must be a positive integer")

	local denseActive = buffer.create(capacity * 4)
	local slotToDense = buffer.create(capacity * 4)
	local gen = buffer.create(capacity * 4)
	local lastHitTarget = buffer.create(capacity * 4)
	local flags = buffer.create(capacity * 2)

	local pos0X = buffer.create(capacity * 8)
	local pos0Y = buffer.create(capacity * 8)
	local pos0Z = buffer.create(capacity * 8)
	local vel0X = buffer.create(capacity * 8)
	local vel0Y = buffer.create(capacity * 8)
	local vel0Z = buffer.create(capacity * 8)

	local t0 = buffer.create(capacity * 8)
	local tEnd = buffer.create(capacity * 8)

	local drag = buffer.create(capacity * 4)
	local gravX = buffer.create(capacity * 4)
	local gravY = buffer.create(capacity * 4)
	local gravZ = buffer.create(capacity * 4)

	local freeSlots = buffer.create(capacity * 4)
	for i = 0, capacity - 1 do
		buffer.writei32(slotToDense, i * 4, -1)
		buffer.writeu32(freeSlots, i * 4, capacity - 1 - i)
	end

	local castShapes: { [number]: any } = {}
	local castSizes: { [number]: vector } = {}
	local localToServerId: { [number]: number } = {}
	local serverToSlot: { [number]: number } = {}
	local slotToServer: { [number]: number } = {}
	local serverToLocal: { [number]: number } = {}

	local store: EntityStore = nil :: any
	store = {
		capacity = capacity,
		activeCount = 0,
		allocFailures = 0,
		denseActive = denseActive,
		slotToDense = slotToDense,
		gen = gen,
		lastHitTarget = lastHitTarget,
		flags = flags,
		pos0X = pos0X,
		pos0Y = pos0Y,
		pos0Z = pos0Z,
		vel0X = vel0X,
		vel0Y = vel0Y,
		vel0Z = vel0Z,
		t0 = t0,
		tEnd = tEnd,
		drag = drag,
		gravX = gravX,
		gravY = gravY,
		gravZ = gravZ,
		castShapes = castShapes,
		castSizes = castSizes,
		localToServerId = localToServerId,
		serverToSlot = serverToSlot,
		freeSlots = freeSlots,
		freeCount = capacity,
		alloc = function(): (number?, number?)
			local count = store.freeCount
			if count == 0 then
				store.allocFailures += 1
				return nil, nil
			end
			count -= 1
			store.freeCount = count
			local slot = buffer.readu32(freeSlots, count * 4)
			local denseIdx = store.activeCount
			store.activeCount = denseIdx + 1

			buffer.writeu32(denseActive, denseIdx * 4, slot)
			buffer.writei32(slotToDense, slot * 4, denseIdx)
			buffer.writeu32(lastHitTarget, slot * 4, 0)
			local a8 = slot * 8
			local a4 = slot * 4
			buffer.writef64(pos0X, a8, 0)
			buffer.writef64(pos0Y, a8, 0)
			buffer.writef64(pos0Z, a8, 0)
			buffer.writef64(vel0X, a8, 0)
			buffer.writef64(vel0Y, a8, 0)
			buffer.writef64(vel0Z, a8, 0)
			buffer.writef64(t0, a8, 0)
			buffer.writef64(tEnd, a8, 0)
			buffer.writef32(drag, a4, 0)
			buffer.writef32(gravX, a4, 0)
			buffer.writef32(gravY, a4, 0)
			buffer.writef32(gravZ, a4, 0)
			buffer.writeu16(flags, slot * 2, 0)
			castShapes[slot] = nil
			castSizes[slot] = nil

			return slot, buffer.readu32(gen, slot * 4)
		end,
		free = function(slot: number, expectedGen: number): boolean
			if not isValidSlot(slot, capacity) then
				return false
			end
			local currentGen = buffer.readu32(gen, slot * 4)
			if currentGen ~= expectedGen then
				return false
			end
			local denseIdx = buffer.readi32(slotToDense, slot * 4)
			if denseIdx < 0 then
				return false
			end

			local lastDense = store.activeCount - 1
			if denseIdx ~= lastDense then
				local movedSlot = buffer.readu32(denseActive, lastDense * 4)
				buffer.writeu32(denseActive, denseIdx * 4, movedSlot)
				buffer.writei32(slotToDense, movedSlot * 4, denseIdx)
			end

			store.activeCount = lastDense
			buffer.writei32(slotToDense, slot * 4, -1)
			buffer.writeu32(gen, slot * 4, (currentGen + 1) % 4294967296)
			local sid = slotToServer[slot]
			if sid ~= nil then
				slotToServer[slot] = nil
				serverToSlot[sid] = nil
				local lid = serverToLocal[sid]
				if lid ~= nil then
					serverToLocal[sid] = nil
					if localToServerId[lid] == sid then
						localToServerId[lid] = nil
					end
				end
			end
			local freed = store.freeCount
			buffer.writeu32(freeSlots, freed * 4, slot)
			store.freeCount = freed + 1
			return true
		end,
		isAlive = function(slot: number, expectedGen: number): boolean
			if not isValidSlot(slot, capacity) then
				return false
			end
			if buffer.readu32(gen, slot * 4) ~= expectedGen then
				return false
			end
			return buffer.readi32(slotToDense, slot * 4) >= 0
		end,
		kill = function(slot: number, expectedGen: number): boolean
			if not store.isAlive(slot, expectedGen) then
				return false
			end
			buffer.writef64(tEnd, slot * 8, -math.huge)
			return true
		end,
		writeState = function(
			slot: number,
			px: number,
			py: number,
			pz: number,
			vx: number,
			vy: number,
			vz: number,
			startTime: number,
			endTime: number,
			k: number,
			gx: number,
			gy: number,
			gz: number,
			projFlags: number,
			expectedGen: number
		): ()
			if not isValidSlot(slot, capacity) then
				return
			end
			if buffer.readu32(gen, slot * 4) ~= expectedGen or buffer.readi32(slotToDense, slot * 4) < 0 then
				return
			end
			local off8 = slot * 8
			local off4 = slot * 4
			local off2 = slot * 2

			buffer.writef64(pos0X, off8, px)
			buffer.writef64(pos0Y, off8, py)
			buffer.writef64(pos0Z, off8, pz)
			buffer.writef64(vel0X, off8, vx)
			buffer.writef64(vel0Y, off8, vy)
			buffer.writef64(vel0Z, off8, vz)
			buffer.writef64(t0, off8, startTime)
			buffer.writef64(tEnd, off8, endTime)

			buffer.writef32(drag, off4, k)
			buffer.writef32(gravX, off4, gx)
			buffer.writef32(gravY, off4, gy)
			buffer.writef32(gravZ, off4, gz)

			buffer.writeu16(flags, off2, projFlags)
		end,
		bindLocalToServer = function(localId: number, serverId: number): ()
			localToServerId[localId] = serverId
			serverToLocal[serverId] = localId
		end,
		resolveServerId = function(idOrLocal: number): number
			local mapped = localToServerId[idOrLocal]
			if mapped ~= nil then
				return mapped
			end
			return idOrLocal
		end,
		bindServerSlot = function(serverId: number, slot: number): ()
			serverToSlot[serverId] = slot
			slotToServer[slot] = serverId
		end,
		unbindServerSlot = function(serverId: number): ()
			local s = serverToSlot[serverId]
			if s ~= nil and slotToServer[s] == serverId then
				slotToServer[s] = nil
			end
			serverToSlot[serverId] = nil
		end,
	}

	return store
end

return EntityStoreModule