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
	countConfirm: ((bytes: number) -> ())?,
}

local function resolveDebug(): DebugSink?
	local root = script.Parent and script.Parent.Parent
	local mod = if root ~= nil then root:FindFirstChild("Debug") else nil
	if mod ~= nil and mod:IsA("ModuleScript") then
		local ok, res = pcall(require, mod)
		if ok then
			return res :: DebugSink
		end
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

local function clampInt(v: number, lo: number, hi: number): number
	if v ~= v then
		return 0
	end
	return math.clamp(math.round(v), lo, hi)
end

local function encodeLocalIdU32(localId: number?): number
	if localId == nil then
		return NO_LOCAL_ID_SENTINEL
	end
	assert(localId >= 0 and localId <= Types.MAX_LOCAL_ID and localId % 1 == 0, "invalid localId")
	return localId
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
	elseif kind == "DynamicWorld" then
		return Types.HitKindId.DYNAMIC_WORLD
	end
	return Types.HitKindId.NONE
end

local INVALID_KIND: Types.HitKind = ("Invalid" :: any) :: Types.HitKind

local SPAWN_HEADER_SIZE = 12
local HIT_PACKET_SIZE = 41
local RESYNC_PACKET_SIZE = 44
local SPAWN_ENTRY_SIZE = 71
local AT = table.freeze({
	id = 0, localId = 4, gen = 8, offsetMs = 12, lifeMs = 14, flags = 16,
	posX = 18, posY = 22, posZ = 26, velX = 30, velY = 34, velZ = 38,
	drag = 42, gravX = 46, gravY = 50, gravZ = 54,
	castShape = 58, sizeX = 59, sizeY = 63, sizeZ = 67,
})
local function frameError(b: buffer, size: number, magic: number): string?
	if buffer.len(b) < 2 then
		return "bad length"
	end
	if buffer.readu8(b, 0) ~= magic then
		return "bad magic or frame type"
	end
	if buffer.readu8(b, 1) ~= Types.WIRE_VERSION then
		return `version {buffer.readu8(b, 1)}, expected {Types.WIRE_VERSION}`
	end
	if buffer.len(b) ~= size then
		return "bad length"
	end
	return nil
end

local function u8ToHitKind(id: number): Types.HitKind?
	if id == Types.HitKindId.HITBOX then
		return "Hitbox"
	elseif id == Types.HitKindId.STATIC_WORLD then
		return "StaticWorld"
	elseif id == Types.HitKindId.DYNAMIC_WORLD then
		return "DynamicWorld"
	end
	return nil
end

function WireCodec.clampU16Ms(seconds: number): number
	if not (seconds > 0) then
		return 0
	end
	local ms = math.round(seconds * 1000)
	if ms > 65535 then
		return 65535
	end
	return ms
end

function WireCodec.clampI16Ms(seconds: number): number
	if seconds ~= seconds then
		return 0
	end
	return math.clamp(math.round(seconds * 1000), -32768, 32767)
end

function WireCodec.quantizeNormalI16(normal: vector): (number, number, number)
	local nxIn = normal.x
	local nyIn = normal.y
	local nzIn = normal.z
	local lenSq = nxIn * nxIn + nyIn * nyIn + nzIn * nzIn
	if not (lenSq > 1e-12 and lenSq < math.huge) then
		return 0, NORMAL_SCALE, 0
	end
	local invLen = 1 / math.sqrt(lenSq)
	local nx = nxIn * invLen
	local ny = nyIn * invLen
	local nz = nzIn * invLen
	return
		math.round(nx * NORMAL_SCALE),
		math.round(ny * NORMAL_SCALE),
		math.round(nz * NORMAL_SCALE)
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

local function isValidCastSize(v: vector): boolean
	local max = Types.MAX_CAST_SIZE
	return v.x > 0 and v.y > 0 and v.z > 0 and v.x <= max and v.y <= max and v.z <= max
end

function WireCodec.encodeSpawnBatch(batch: Types.SpawnBatchWire): buffer
	local entries = batch.entries
	local count = math.min(#entries, 65535)
	if #entries > count then
		warn(`BallisticCast: spawn batch encode truncated, {#entries - count} entries dropped`)
	end
	local totalSize = SPAWN_HEADER_SIZE + count * SPAWN_ENTRY_SIZE
	local out = buffer.create(totalSize)

	buffer.writeu8(out, 0, Types.WireMagic.SPAWN)
	buffer.writeu8(out, 1, Types.WIRE_VERSION)
	buffer.writef64(out, 2, batch.batchT0)
	buffer.writeu16(out, 10, clampInt(count, 0, 65535))

	local offset = SPAWN_HEADER_SIZE
	for i = 1, count do
		local e = entries[i]
		local localIdVal = encodeLocalIdU32(e.localId)
		buffer.writeu32(out, offset + AT.id, clampInt(e.id, 0, 4294967295))
		buffer.writeu32(out, offset + AT.localId, clampInt(localIdVal, 0, 4294967295))
		buffer.writeu32(out, offset + AT.gen, clampInt(e.gen, 0, 4294967295))
		buffer.writei16(out, offset + AT.offsetMs, clampInt(e.offsetMs, -32768, 32767))
		buffer.writeu16(out, offset + AT.lifeMs, clampInt(e.lifeMs, 0, 65535))
		buffer.writeu16(out, offset + AT.flags, clampInt(e.flags, 0, 65535))
		buffer.writei32(out, offset + AT.posX, clampInt(e.pos0QX, -2147483648, 2147483647))
		buffer.writei32(out, offset + AT.posY, clampInt(e.pos0QY, -2147483648, 2147483647))
		buffer.writei32(out, offset + AT.posZ, clampInt(e.pos0QZ, -2147483648, 2147483647))
		buffer.writei32(out, offset + AT.velX, clampInt(e.vel0QX, -2147483648, 2147483647))
		buffer.writei32(out, offset + AT.velY, clampInt(e.vel0QY, -2147483648, 2147483647))
		buffer.writei32(out, offset + AT.velZ, clampInt(e.vel0QZ, -2147483648, 2147483647))
		buffer.writef32(out, offset + AT.drag, e.drag)
		buffer.writef32(out, offset + AT.gravX, e.gravX)
		buffer.writef32(out, offset + AT.gravY, e.gravY)
		buffer.writef32(out, offset + AT.gravZ, e.gravZ)
		local shapeId: number? = Types.CastShapeId[e.castShape]
		assert(shapeId ~= nil, "invalid castShape")
		buffer.writeu8(out, offset + AT.castShape, shapeId)
		local size = vector.zero
		if e.castShape ~= "Raycast" then
			size = e.castSize or vector.zero
			assert(isValidCastSize(size), "invalid castSize")
		end
		buffer.writef32(out, offset + AT.sizeX, size.x)
		buffer.writef32(out, offset + AT.sizeY, size.y)
		buffer.writef32(out, offset + AT.sizeZ, size.z)
		offset += SPAWN_ENTRY_SIZE
	end

	if DebugModule ~= nil then
		DebugModule.countWire(totalSize, count, 0, 0)
	end

	return out
end

local function corruptBatch(b: buffer, reason: string): Types.SpawnBatchWire
	warn(`BallisticCast: rejected spawn batch frame ({buffer.len(b)} bytes): {reason}`)
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), 0, 0, 0)
	end
	return { version = 0, decodeError = reason, batchT0 = 0 / 0, entries = {} }
end

function WireCodec.decodeSpawnBatch(b: buffer): Types.SpawnBatchWire
	if buffer.len(b) < SPAWN_HEADER_SIZE then
		return corruptBatch(b, "bad length")
	end
	if buffer.readu8(b, 0) ~= Types.WireMagic.SPAWN then
		return corruptBatch(b, "bad magic or frame type")
	end
	if buffer.readu8(b, 1) ~= Types.WIRE_VERSION then
		return corruptBatch(b, `version {buffer.readu8(b, 1)}, expected {Types.WIRE_VERSION}`)
	end
	local batchT0 = buffer.readf64(b, 2)
	local count = buffer.readu16(b, 10)
	if buffer.len(b) ~= SPAWN_HEADER_SIZE + SPAWN_ENTRY_SIZE * count then
		return corruptBatch(b, "bad length")
	end
	local entries: { Types.SpawnEntryWire } = table.create(count, nil :: any)
	local offset = SPAWN_HEADER_SIZE

	for i = 1, count do
		local idVal = buffer.readu32(b, offset + AT.id)
		local rawLocal = buffer.readu32(b, offset + AT.localId)
		local genVal = buffer.readu32(b, offset + AT.gen)
		local offsetMsVal = buffer.readi16(b, offset + AT.offsetMs)
		local lifeMsVal = buffer.readu16(b, offset + AT.lifeMs)
		local flagsVal = buffer.readu16(b, offset + AT.flags)
		local pqx = buffer.readi32(b, offset + AT.posX)
		local pqy = buffer.readi32(b, offset + AT.posY)
		local pqz = buffer.readi32(b, offset + AT.posZ)
		local vqx = buffer.readi32(b, offset + AT.velX)
		local vqy = buffer.readi32(b, offset + AT.velY)
		local vqz = buffer.readi32(b, offset + AT.velZ)
		local dragVal = buffer.readf32(b, offset + AT.drag)
		local gravXVal = buffer.readf32(b, offset + AT.gravX)
		local gravYVal = buffer.readf32(b, offset + AT.gravY)
		local gravZVal = buffer.readf32(b, offset + AT.gravZ)
		local shapeVal: Types.CastShape? = Types.CastShapeName[buffer.readu8(b, offset + AT.castShape)] :: Types.CastShape?
		local sizeVal = vector.create(buffer.readf32(b, offset + AT.sizeX), buffer.readf32(b, offset + AT.sizeY), buffer.readf32(b, offset + AT.sizeZ))

		if shapeVal == nil then
			return corruptBatch(b, "bad cast shape")
		end
		if shapeVal ~= "Raycast" and not isValidCastSize(sizeVal) then
			return corruptBatch(b, "bad cast size")
		end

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
			castShape = shapeVal :: Types.CastShape,
			castSize = if sizeVal ~= vector.zero then sizeVal else nil,
		}
		offset += SPAWN_ENTRY_SIZE
	end

	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), count, 0, 0)
	end

	return {
		version = Types.WIRE_VERSION,
		batchT0 = batchT0,
		entries = entries,
	}
end

local function encodeHitPacket(
	magic: number,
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
	assert(timeStamp == timeStamp and math.abs(timeStamp) < math.huge, "non-finite hit timestamp")
	local out = buffer.create(HIT_PACKET_SIZE)
	buffer.writeu8(out, 0, magic)
	buffer.writeu8(out, 1, Types.WIRE_VERSION)
	buffer.writeu32(out, 2, clampInt(idVal, 0, 4294967295))
	buffer.writeu32(out, 6, clampInt(genVal, 0, 4294967295))
	buffer.writeu8(out, 10, hitKindToU8(hitKind))
	buffer.writeu32(out, 11, clampInt(targetId, 0, 4294967295))
	buffer.writef64(out, 15, timeStamp)
	buffer.writei32(out, 23, clampInt(pqx, -2147483648, 2147483647))
	buffer.writei32(out, 27, clampInt(pqy, -2147483648, 2147483647))
	buffer.writei32(out, 31, clampInt(pqz, -2147483648, 2147483647))
	buffer.writei16(out, 35, clampInt(nqx, -32768, 32767))
	buffer.writei16(out, 37, clampInt(nqy, -32768, 32767))
	buffer.writei16(out, 39, clampInt(nqz, -32768, 32767))
	return out
end

local function decodeHitPacket(b: buffer, magic: number): (
	number,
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
	number,
	string?
	)
	local err = frameError(b, HIT_PACKET_SIZE, magic)
	if err == nil and u8ToHitKind(buffer.readu8(b, 10)) == nil then
		err = "bad hit kind"
	end
	if err == nil and not (math.abs(buffer.readf64(b, 15)) < math.huge) then
		err = "non-finite timestamp"
	end
	if err ~= nil then
		warn(`BallisticCast: rejected hit frame ({buffer.len(b)} bytes): {err}`)
		return 0, NO_LOCAL_ID_SENTINEL, 0, INVALID_KIND, 0, 0, 0, 0, 0, 0, 0, 0, err
	end
	local idVal = buffer.readu32(b, 2)
	local genVal = buffer.readu32(b, 6)
	local kindVal: Types.HitKind = (u8ToHitKind(buffer.readu8(b, 10)) :: any) :: Types.HitKind
	local targetId = buffer.readu32(b, 11)
	local timeStamp = buffer.readf64(b, 15)
	local pqx = buffer.readi32(b, 23)
	local pqy = buffer.readi32(b, 27)
	local pqz = buffer.readi32(b, 31)
	local nqx = buffer.readi16(b, 35)
	local nqy = buffer.readi16(b, 37)
	local nqz = buffer.readi16(b, 39)
	return Types.WIRE_VERSION, idVal, genVal, kindVal, targetId, timeStamp, pqx, pqy, pqz, nqx, nqy, nqz, nil
end

function WireCodec.encodeHitClaim(claim: Types.HitClaimWire): buffer
	local out = encodeHitPacket(
		Types.WireMagic.HIT_CLAIM,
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
	local version, idVal, genVal, kindVal, targetId, timeStamp, pqx, pqy, pqz, nqx, nqy, nqz, err = decodeHitPacket(b, Types.WireMagic.HIT_CLAIM)
	if DebugModule ~= nil and err == nil then
		DebugModule.countWire(buffer.len(b), 0, 1, 0)
	end
	return {
		version = version,
		decodeError = err,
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
		Types.WireMagic.HIT_CONFIRM,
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
		if DebugModule.countConfirm ~= nil then
			DebugModule.countConfirm(buffer.len(out))
		else
			DebugModule.countWire(buffer.len(out), 0, 1, 0)
		end
	end
	return out
end

function WireCodec.decodeHitConfirm(b: buffer): Types.HitConfirmWire
	local version, idVal, genVal, kindVal, targetId, timeStamp, pqx, pqy, pqz, nqx, nqy, nqz, err = decodeHitPacket(b, Types.WireMagic.HIT_CONFIRM)
	if DebugModule ~= nil and err == nil then
		if DebugModule.countConfirm ~= nil then
			DebugModule.countConfirm(buffer.len(b))
		else
			DebugModule.countWire(buffer.len(b), 0, 1, 0)
		end
	end
	return {
		version = version,
		decodeError = err,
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
	local out = buffer.create(RESYNC_PACKET_SIZE)
	buffer.writeu8(out, 0, Types.WireMagic.RESYNC)
	buffer.writeu8(out, 1, Types.WIRE_VERSION)
	buffer.writeu32(out, 2, clampInt(resync.id, 0, 4294967295))
	buffer.writeu32(out, 6, clampInt(resync.gen, 0, 4294967295))
	buffer.writeu16(out, 10, clampInt(resync.flags, 0, 65535))
	buffer.writef64(out, 12, resync.tSync)
	buffer.writei32(out, 20, clampInt(resync.posQX, -2147483648, 2147483647))
	buffer.writei32(out, 24, clampInt(resync.posQY, -2147483648, 2147483647))
	buffer.writei32(out, 28, clampInt(resync.posQZ, -2147483648, 2147483647))
	buffer.writei32(out, 32, clampInt(resync.velQX, -2147483648, 2147483647))
	buffer.writei32(out, 36, clampInt(resync.velQY, -2147483648, 2147483647))
	buffer.writei32(out, 40, clampInt(resync.velQZ, -2147483648, 2147483647))
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(out), 0, 0, 1)
	end
	return out
end

function WireCodec.decodeResync(b: buffer): Types.ResyncWire
	local err = frameError(b, RESYNC_PACKET_SIZE, Types.WireMagic.RESYNC)
	if err ~= nil then
		warn(`BallisticCast: rejected resync frame ({buffer.len(b)} bytes): {err}`)
		return {
			version = 0,
			decodeError = err,
			id = NO_LOCAL_ID_SENTINEL,
			gen = 0,
			flags = 0,
			tSync = 0,
			posQX = 0,
			posQY = 0,
			posQZ = 0,
			velQX = 0,
			velQY = 0,
			velQZ = 0,
		}
	end
	if DebugModule ~= nil then
		DebugModule.countWire(buffer.len(b), 0, 0, 1)
	end
	return {
		version = Types.WIRE_VERSION,
		id = buffer.readu32(b, 2),
		gen = buffer.readu32(b, 6),
		flags = buffer.readu16(b, 10),
		tSync = buffer.readf64(b, 12),
		posQX = buffer.readi32(b, 20),
		posQY = buffer.readi32(b, 24),
		posQZ = buffer.readi32(b, 28),
		velQX = buffer.readi32(b, 32),
		velQY = buffer.readi32(b, 36),
		velQZ = buffer.readi32(b, 40),
	}
end

return WireCodec