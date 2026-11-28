--!strict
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

export type EntityStore = {
	capacity: number,
	activeCount: number,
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
	localToServerId: { [number]: number },
	serverToSlot: { [number]: number },
	freeStack: { number },
	alloc: () -> (number?, number?),
	free: (slot: number, expectedGen: number) -> boolean,
	isAlive: (slot: number, expectedGen: number) -> boolean,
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
		flags: number
	) -> (),
	bindLocalToServer: (localId: number, serverId: number) -> (),
	resolveServerId: (idOrLocal: number) -> number,
	bindServerSlot: (serverId: number, slot: number) -> (),
	unbindServerSlot: (serverId: number) -> (),
}

local EntityStoreModule = {}

function EntityStoreModule.new(capacity: number): EntityStore
	assert(capacity > 0, "capacity must be > 0")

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

	local freeStack: { number } = table.create(capacity, nil :: any)
	for i = capacity - 1, 0, -1 do
		buffer.writei32(slotToDense, i * 4, -1)
		table.insert(freeStack, i)
	end

	local self: EntityStore = {
		capacity = capacity,
		activeCount = 0,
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
		localToServerId = {},
		serverToSlot = {},
		freeStack = freeStack,
		alloc = nil :: any,
		free = nil :: any,
		isAlive = nil :: any,
		writeState = nil :: any,
		bindLocalToServer = nil :: any,
		resolveServerId = nil :: any,
		bindServerSlot = nil :: any,
		unbindServerSlot = nil :: any,
	}

	self.alloc = function(): (number?, number?)
		local count = #freeStack
		if count == 0 then
			return nil, nil
		end
		local slot = freeStack[count]
		freeStack[count] = nil

		local denseIdx = self.activeCount
		self.activeCount = denseIdx + 1

		buffer.writeu32(self.denseActive, denseIdx * 4, slot)
		buffer.writei32(self.slotToDense, slot * 4, denseIdx)
		buffer.writeu32(self.lastHitTarget, slot * 4, 0)

		local currentGen = buffer.readu32(self.gen, slot * 4)
		return slot, currentGen
	end

	self.free = function(slot: number, expectedGen: number): boolean
		if slot < 0 or slot >= self.capacity then
			return false
		end
		local currentGen = buffer.readu32(self.gen, slot * 4)
		if currentGen ~= expectedGen then
			return false
		end
		local denseIdx = buffer.readi32(self.slotToDense, slot * 4)
		if denseIdx < 0 then
			return false
		end

		local lastDense = self.activeCount - 1
		if denseIdx ~= lastDense then
			local movedSlot = buffer.readu32(self.denseActive, lastDense * 4)
			buffer.writeu32(self.denseActive, denseIdx * 4, movedSlot)
			buffer.writei32(self.slotToDense, movedSlot * 4, denseIdx)
		end

		self.activeCount = lastDense
		buffer.writei32(self.slotToDense, slot * 4, -1)
		buffer.writeu32(self.gen, slot * 4, (currentGen + 1) % 4294967296)
		table.insert(freeStack, slot)
		return true
	end

	self.isAlive = function(slot: number, expectedGen: number): boolean
		if slot < 0 or slot >= self.capacity then
			return false
		end
		if buffer.readu32(self.gen, slot * 4) ~= expectedGen then
			return false
		end
		return buffer.readi32(self.slotToDense, slot * 4) >= 0
	end

	self.writeState = function(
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
		projFlags: number
	): ()
		local off8 = slot * 8
		local off4 = slot * 4
		local off2 = slot * 2

		buffer.writef64(self.pos0X, off8, px)
		buffer.writef64(self.pos0Y, off8, py)
		buffer.writef64(self.pos0Z, off8, pz)
		buffer.writef64(self.vel0X, off8, vx)
		buffer.writef64(self.vel0Y, off8, vy)
		buffer.writef64(self.vel0Z, off8, vz)
		buffer.writef64(self.t0, off8, startTime)
		buffer.writef64(self.tEnd, off8, endTime)

		buffer.writef32(self.drag, off4, k)
		buffer.writef32(self.gravX, off4, gx)
		buffer.writef32(self.gravY, off4, gy)
		buffer.writef32(self.gravZ, off4, gz)

		buffer.writeu16(self.flags, off2, projFlags)
	end

	self.bindLocalToServer = function(localId: number, serverId: number): ()
		self.localToServerId[localId] = serverId
	end

	self.resolveServerId = function(idOrLocal: number): number
		local mapped = self.localToServerId[idOrLocal]
		if mapped ~= nil then
			return mapped
		end
		return idOrLocal
	end

	self.bindServerSlot = function(serverId: number, slot: number): ()
		self.serverToSlot[serverId] = slot
	end

	self.unbindServerSlot = function(serverId: number): ()
		self.serverToSlot[serverId] = nil
	end

	return self
end

return EntityStoreModule