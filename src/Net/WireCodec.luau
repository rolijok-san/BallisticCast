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

    Raw binary buffer codec for SpawnBatch, HitClaim, HitConfirm, and Resync frames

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
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local Types = require(script.Parent.Parent.Types)

type DebugSink = {
	countWire: (bytes: number, spawns: number, hits: number, resyncs: number) -> (),
}

local function resolveDebug(): DebugSink?
	local root = script.Parent and script.Parent.Parent
	local mod = if root ~= nil then root:FindFirstChild("Debug") else nil
	if mod ~= nil and mod:IsA("ModuleScript") then
		return require(mod) :: DebugSink
	end
	return nil
end

local DebugModule: DebugSink? = resolveDebug()

export type WireCodec = {
	encodeSpawnBatch: (batch: Types.SpawnBatchWire) -> buffer,
	decodeSpawnBatch: (b: buffer) -> Types.SpawnBatchWire,
	encodeHitClaim: (claim: Types.HitClaimWire) -> buffer,
	decodeHitClaim: (b: buffer) -> Types.HitClaimWire,
	encodeHitConfirm: (confirm: Types.HitConfirmWire) -> buffer,
	decodeHitConfirm: (b: buffer) -> Types.HitConfirmWire,
	encodeResync: (resync: Types.ResyncWire) -> buffer,
	decodeResync: (b: buffer) -> Types.ResyncWire,
	clampU16Ms: (seconds: number) -> number,
	clampI16Ms: (seconds: number) -> number,
	quantizeNormalI16: (normal: vector) -> (number, number, number),
	dequantizeNormalF64: (nxQ: number, nyQ: number, nzQ: number) -> vector,
}

local WireCodec = {}

local NORMAL_SCALE = 32767
local INV_NORMAL_SCALE = 1 / 32767
local NO_LOCAL_ID_SENTINEL = 0xFFFFFFFF
local MAX_LOCAL_ID = 0xFFFFFFFE

local function encodeLocalIdU32(localId: number?): number
	if localId == nil then
		return NO_LOCAL_ID_SENTINEL
	end
	local floored = math.floor(localId)
	if floored < 0 then
		return 0
	elseif floored > MAX_LOCAL_ID then
		return MAX_LOCAL_ID
	end
	return floored
end

local function decodeLocalIdU32(raw: number): number?
	if raw == NO_LOCAL_ID_SENTINEL then
		return nil
	end
	return raw
end

local function hitKindToU8(kind: Types.HitKind): number
	if kind == "Hitbox" then
		return Types.HitKindId.HITBOX
	elseif kind == "StaticWorld" then
		return Types.HitKindId.STATIC_WORLD
	else
		return Types.HitKindId.DYNAMIC_WORLD
	end
end

local function u8ToHitKind(id: number): Types.HitKind
	local result: string
	if id == Types.HitKindId.HITBOX then
		result = "Hitbox"
	elseif id == Types.HitKindId.STATIC_WORLD then
		result = "StaticWorld"
	else
		result = "DynamicWorld"
	end
	return (result :: any) :: Types.HitKind
end

function WireCodec.clampU16Ms(seconds: number): number
	if seconds <= 0 then
		return 0
	end
	local ms = math.floor(seconds * 1000 + 0.5)
	if ms > 65535 then
		return 65535
	end
	return ms
end

function WireCodec.clampI16Ms(seconds: number): number
	return math.clamp(math.floor(seconds * 1000 + 0.5), -32768, 32767)
end

function WireCodec.quantizeNormalI16(normal: vector): (number, number, number)
	local nxIn = normal.x
	local nyIn = normal.y
	local nzIn = normal.z
	local lenSq = nxIn * nxIn + nyIn * nyIn + nzIn * nzIn
	local invLen = if lenSq > 1e-12 then 1 / math.sqrt(lenSq) else 0
	local nx = nxIn * invLen
	local ny = nyIn * invLen
	local nz = nzIn * invLen
	return
		math.floor(nx * NORMAL_SCALE + 0.5),
		math.floor(ny * NORMAL_SCALE + 0.5),
		math.floor(nz * NORMAL_SCALE + 0.5)
end

function WireCodec.dequantizeNormalF64(nxQ: number, nyQ: number, nzQ: number): vector
	local vx = nxQ * INV_NORMAL_SCALE
	local vy = nyQ * INV_NORMAL_SCALE
	local vz = nzQ * INV_NORMAL_SCALE
	local lenSq = vx * vx + vy * vy + vz * vz
	if lenSq > 1e-12 then
		local invLen = 1 / math.sqrt(lenSq)
		return vector.create(vx * invLen, vy * invLen, vz * invLen)
	end
	return vector.create(0, 1, 0)
end

function WireCodec.encodeSpawnBatch(batch: Types.SpawnBatchWire): buffer
	local entries = batch.entries
	local count = #entries
	local entrySize = 56
	local totalSize = 10 + count * entrySize
	local out = buffer.create(totalSize)

	buffer.writef64(out, 0, batch.batchT0)
	buffer.writeu16(out, 8, count)

	local offset = 10
	for i = 1, count do
		local e = entries[i]
		local localIdVal = encodeLocalIdU32(e.localId)
		buffer.writeu32(out, offset, e.id)
		buffer.writeu32(out, offset + 4, localIdVal)
		buffer.writeu16(out, offset + 8, e.gen)
		buffer.writei16(out, offset + 10, e.offsetMs)
		buffer.writeu16(out, offset + 12, e.lifeMs)
		buffer.writeu16(out, offset + 14, e.flags)
		buffer.writei32(out, offset + 16, e.pos0QX)
		buffer.writei32(out, offset + 20, e.pos0QY)
		buffer.writei32(out, offset + 24, e.pos0QZ)
		buffer.writei32(out, offset + 28, e.vel0QX)
		buffer.writei32(out, offset + 32, e.vel0QY)
		buffer.writei32(out, offset + 36, e.vel0QZ)
		buffer.writef32(out, offset + 40, e.drag)
		buffer.writef32(out, offset + 44, e.gravX)
		buffer.writef32(out, offset + 48, e.gravY)
		buffer.writef32(out, offset + 52, e.gravZ)
		offset += entrySize
	end

	if DebugModule ~= nil then
		DebugModule.countWire(totalSize, count, 0, 0)
	end

	return out
end

function WireCodec.decodeSpawnBatch(b: buffer): Types.SpawnBatchWire
	if buffer.len(b) < 10 then
		return { batchT0 = 0, entries = {} }
	end
	local batchT0 = buffer.readf64(b, 0)
	local count = buffer.readu16(b, 8)
	if buffer.len(b) < 10 + 56 * count then
		return { batchT0 = 0, entries = {} }
	end
	local entries: { Types.SpawnEntryWire } = table.create(count, nil :: any)
	local entrySize = 56
	local offset = 10

	for i = 1, count do
		local idVal = buffer.readu32(b, offset)
		local rawLocal = buffer.readu32(b, offset + 4)
		local genVal = buffer.readu16(b, offset + 8)
		local offsetMsVal = buffer.readi16(b, offset + 10)
		local lifeMsVal = buffer.readu16(b, offset + 12)
		local flagsVal = buffer.readu16(b, offset + 14)
		local pqx = buffer.readi32(b, offset + 16)
		local pqy = buffer.readi32(b, offset + 20)
		local pqz = buffer.readi32(b, offset + 24)
		local vqx = buffer.readi32(b, offset + 28)
		local vqy = buffer.readi32(b, offset + 32)
		local vqz = buffer.readi32(b, offset + 36)
		local dragVal = buffer.readf32(b, offset + 40)
		local gravXVal = buffer.readf32(b, offset + 44)
		local gravYVal = buffer.readf32(b, offset + 48)
		local gravZVal = buffer.readf32(b, offset + 52)

		entries[i] = {
			id = idVal,
			localId = decodeLocalIdU32(rawLocal),
			gen = genVal,
			offsetMs = offsetMsVal,
			lifeMs = lifeMsVal,
			pos0QX = pqx,
			pos0QY = pqy,
			pos0QZ = pqz,
			vel0QX = vqx,
			vel0QY = vqy,
			vel0QZ = vqz,
			drag = dragVal,
			gravX = gravXVal,
			gravY = gravYVal,
			gravZ = gravZVal,
			flags = flagsVal,
		}
		offset += entrySize
	end

	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), count, 0, 0)
	end

	return {
		batchT0 = batchT0,
		entries = entries,
	}
end

local function encodeHitPacket(
	idVal: number,
	genVal: number,
	hitKind: Types.HitKind,
	targetId: number,
	timeStamp: number,
	pqx: number,
	pqy: number,
	pqz: number,
	nqx: number,
	nqy: number,
	nqz: number
): buffer
	local out = buffer.create(37)
	buffer.writeu32(out, 0, idVal)
	buffer.writeu16(out, 4, genVal)
	buffer.writeu8(out, 6, hitKindToU8(hitKind))
	buffer.writeu32(out, 7, targetId)
	buffer.writef64(out, 11, timeStamp)
	buffer.writei32(out, 19, pqx)
	buffer.writei32(out, 23, pqy)
	buffer.writei32(out, 27, pqz)
	buffer.writei16(out, 31, nqx)
	buffer.writei16(out, 33, nqy)
	buffer.writei16(out, 35, nqz)
	return out
end

local function decodeHitPacket(b: buffer): (
	number,
	number,
	Types.HitKind,
	number,
	number,
	number,
	number,
	number,
	number,
	number,
	number
	)
	local idVal = buffer.readu32(b, 0)
	local genVal = buffer.readu16(b, 4)
	local kindVal: Types.HitKind = u8ToHitKind(buffer.readu8(b, 6))
	local targetId = buffer.readu32(b, 7)
	local timeStamp = buffer.readf64(b, 11)
	local pqx = buffer.readi32(b, 19)
	local pqy = buffer.readi32(b, 23)
	local pqz = buffer.readi32(b, 27)
	local nqx = buffer.readi16(b, 31)
	local nqy = buffer.readi16(b, 33)
	local nqz = buffer.readi16(b, 35)
	return idVal, genVal, kindVal, targetId, timeStamp, pqx, pqy, pqz, nqx, nqy, nqz
end

function WireCodec.encodeHitClaim(claim: Types.HitClaimWire): buffer
	local out = encodeHitPacket(
		claim.id,
		claim.gen,
		claim.hitKind,
		claim.targetId,
		claim.tClaim,
		claim.posQX,
		claim.posQY,
		claim.posQZ,
		claim.normalQX,
		claim.normalQY,
		claim.normalQZ
	)
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(out), 0, 1, 0)
	end
	return out
end

function WireCodec.decodeHitClaim(b: buffer): Types.HitClaimWire
	local idVal, genVal, kindVal, targetId, timeStamp, pqx, pqy, pqz, nqx, nqy, nqz = decodeHitPacket(b)
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), 0, 1, 0)
	end
	return {
		id = idVal,
		gen = genVal,
		hitKind = (kindVal :: any) :: Types.HitKind,
		targetId = targetId,
		tClaim = timeStamp,
		posQX = pqx,
		posQY = pqy,
		posQZ = pqz,
		normalQX = nqx,
		normalQY = nqy,
		normalQZ = nqz,
	}
end

function WireCodec.encodeHitConfirm(confirm: Types.HitConfirmWire): buffer
	local out = encodeHitPacket(
		confirm.id,
		confirm.gen,
		confirm.hitKind,
		confirm.targetId,
		confirm.tHit,
		confirm.posQX,
		confirm.posQY,
		confirm.posQZ,
		confirm.normalQX,
		confirm.normalQY,
		confirm.normalQZ
	)
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(out), 0, 1, 0)
	end
	return out
end

function WireCodec.decodeHitConfirm(b: buffer): Types.HitConfirmWire
	local idVal, genVal, kindVal, targetId, timeStamp, pqx, pqy, pqz, nqx, nqy, nqz = decodeHitPacket(b)
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), 0, 1, 0)
	end
	return {
		id = idVal,
		gen = genVal,
		hitKind = (kindVal :: any) :: Types.HitKind,
		targetId = targetId,
		tHit = timeStamp,
		posQX = pqx,
		posQY = pqy,
		posQZ = pqz,
		normalQX = nqx,
		normalQY = nqy,
		normalQZ = nqz,
	}
end

function WireCodec.encodeResync(resync: Types.ResyncWire): buffer
	local out = buffer.create(42)
	buffer.writeu32(out, 0, resync.id)
	buffer.writeu16(out, 4, resync.gen)
	buffer.writeu16(out, 6, resync.flags)
	buffer.writef64(out, 8, resync.tSync)
	buffer.writei32(out, 16, resync.posQX)
	buffer.writei32(out, 20, resync.posQY)
	buffer.writei32(out, 24, resync.posQZ)
	buffer.writei32(out, 28, resync.velQX)
	buffer.writei32(out, 32, resync.velQY)
	buffer.writei32(out, 36, resync.velQZ)
	buffer.writeu16(out, 40, 0)
	if DebugModule ~= nil then
		DebugModule.countWire(42, 0, 0, 1)
	end
	return out
end

function WireCodec.decodeResync(b: buffer): Types.ResyncWire
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), 0, 0, 1)
	end
	return {
		id = buffer.readu32(b, 0),
		gen = buffer.readu16(b, 4),
		flags = buffer.readu16(b, 6),
		tSync = buffer.readf64(b, 8),
		posQX = buffer.readi32(b, 16),
		posQY = buffer.readi32(b, 20),
		posQZ = buffer.readi32(b, 24),
		velQX = buffer.readi32(b, 28),
		velQY = buffer.readi32(b, 32),
		velQZ = buffer.readi32(b, 36),
	}
end

return WireCodec