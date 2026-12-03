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

    ParallelCodec: allocation-free wire format between the serial phase and Actor workers

    Rationale (measured in Studio, 4 Actors, 200 hitboxes, 300 static boxes):
      table payloads  n=4096 : send 8.8 ms, round trip x4 actors 37.0 ms (deep copy, linear in tables and fields)
      buffer payloads n=4096 : send 0.22 ms, round trip x4 actors 2.6 ms
      ping floor              : 0.29 ms
    Every message therefore carries buffers only; tables exist solely inside the worker VM.

    HEADER (f64 slots, 8 bytes each, 18 slots, 144 bytes):
      0 tickId | 1 dt | 2 now | 3 pierceCap | 4 ricochetCap | 5 reentryEpsilon | 6 projRadius
      7 maxChordLength | 8 sagittaEpsilon | 9 maxSplits | 10 hitboxCellSize | 11 worldCellSize | 12 sweepDt
      13 defaultCastShapeId (Types.CastShapeId) | 14 defaultSizeX | 15 defaultSizeY | 16 defaultSizeZ | 17 version

    JOB RECORD (116 bytes, one per projectile span):
       0 u32 slot | 4 u32 gen | 8 u32 ignoreTarget | 12 u16 flags | 14 u8 castShapeId | 15 u8 version
      16 f64 tBase | 24 f64 tStart | 32 f64 tEnd
      40 f64 x0 | 48 f64 y0 | 56 f64 z0 | 64 f64 vx0 | 72 f64 vy0 | 80 f64 vz0
      88 f32 drag | 92 f32 gravX | 96 f32 gravY | 100 f32 gravZ
      104 f32 sizeX | 108 f32 sizeY | 112 f32 sizeZ
      Span endpoints are not transmitted: the worker re-evaluates ClosedFormLTI at (tStart - tBase) and (tEnd - tBase),
      which is bit-identical to the serial builder because both subtract the same f64 operands.

    HITBOX RECORD (96 bytes, f64 throughout so the swept tests match the serial path exactly):
       0 u32 id | 4 u32 kind (0 Sphere, 1 Capsule) | 8 f64 radius
      16 f64 cx cy cz | 40 f64 ax ay az | 64 f64 vx vy vz | 88 u32 lastSeenTick | 92 reserved

    STATIC SNAPSHOT: u32 hashed cell keys of WorldGrid.occupiedCells, plus the dynamic-part Instance list used as the
    static raycast exclusion filter. Both are re-sent to an Actor only when WorldGrid.version differs from the version
    that Actor last received.

    RESULT BUFFER: 12 byte header (u32 recordCount, u32 hitCount, u32 version), recordCount x 72 byte slot records, hitCount x 72 byte hits.
      slot record: 0 u32 slot | 4 u32 gen | 8 u8 bits (1 expired, 2 rebased, 4 terminated, 8 settled) | 9 u8 reserved
                   10 u16 pierceUsed | 12 u16 ricochetUsed | 14 u16 hitCount | 16 f64 baseX baseY baseZ velX velY velZ tBase
                   (endX/Y/Z are not transmitted: unpack sets them to base when rebased, else 0)
      hit record : 0 u32 kind (1 Hitbox, 2 StaticWorld, 3 DynamicWorld) | 4 u32 targetId | 8 f64 tHit | 16 f64 distanceSq
                   24 f64 px py pz | 48 f64 nx ny nz
      Slots with no hit, no rebase and no expiry are omitted; applying them is a no-op, so the serial apply cost scales
      with events rather than with projectile count. Hits of slot k are the next hitCount hits after those of earlier records.

    Determinism: results are applied in ascending batch order regardless of arrival order.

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
local ClosedFormLTI = require(script.Parent.Parent.Math.ClosedFormLTI)
local EntityStoreModule = require(script.Parent.Parent.Core.EntityStore)
local HitboxGridModule = require(script.Parent.Parent.Core.HitboxGrid)
local WorldGridModule = require(script.Parent.Parent.Core.WorldGrid)
local SweptCollisionModule = require(script.Parent.Parent.Pipeline.SweptCollision)
local StepperModule = require(script.Parent.Stepper)

local JOB_STRIDE = 116
local HITBOX_STRIDE = 96
local RESULT_STRIDE = 72
local HIT_STRIDE = 72
local RESULT_HEADER = 12
local HEADER_BYTES = 144
local VERSION = 2
local MAX_U16 = 65535

local HIT_KIND_NAMES = table.freeze({
	"Hitbox" :: Types.HitKind,
	"StaticWorld" :: Types.HitKind,
	"DynamicWorld" :: Types.HitKind,
})

local ARRAY_KEYS: { string } = table.freeze({
	"slots", "gens", "startXs", "startYs", "startZs", "endXs", "endYs", "endZs",
	"tStarts", "tEnds", "flagsList", "projRadii", "castShapes", "castSizes",
	"ignoreTargets", "hasDynamicList",
	"baseXs", "baseYs", "baseZs", "velXs", "velYs", "velZs",
	"drags", "gravXs", "gravYs", "gravZs", "tBases",
})

local EMPTY_HITS: { Types.HitCandidate } = {} :: { Types.HitCandidate }

export type JobScratch = {
	prevN: number,
	job: StepperModule.WorkerBatchJob,
}

local Codec = {}

Codec.JOB_STRIDE = JOB_STRIDE
Codec.HITBOX_STRIDE = HITBOX_STRIDE
Codec.RESULT_STRIDE = RESULT_STRIDE
Codec.HIT_STRIDE = HIT_STRIDE

local function hitKindToId(kind: Types.HitKind): number
	if kind == "Hitbox" then
		return 1
	elseif kind == "StaticWorld" then
		return 2
	elseif kind == "DynamicWorld" then
		return 3
	end
	return 0
end

local warnedBlockNoSize = false

local function shapeToId(shape: SweptCollisionModule.CastShape?, radius: number, size: vector?): number
	if shape == "Blockcast" and size == nil and not warnedBlockNoSize then
		warnedBlockNoSize = true
		warn("BallisticCast: Blockcast without castSize, resolving by projectile radius")
	end
	if shape == "Blockcast" and size ~= nil then
		return Types.CastShapeId.Blockcast
	end
	if shape == "Raycast" then
		return Types.CastShapeId.Raycast
	end
	if shape == "Spherecast" then
		return Types.CastShapeId.Spherecast
	end
	return if radius > 0 then Types.CastShapeId.Spherecast else Types.CastShapeId.Raycast
end

local function isSizeComponent(v: number): boolean
	return v == v and math.abs(v) < math.huge
end

local function assertHeader(hdr: buffer): ()
	assert(buffer.len(hdr) == HEADER_BYTES and buffer.readf64(hdr, 136) == VERSION, "ParallelCodec: header version or length mismatch")
end

function Codec.packHeader(
	tickId: number,
	dt: number,
	now: number,
	pierceCap: number,
	ricochetCap: number,
	reentryEpsilon: number,
	projRadius: number,
	maxChord: number,
	sagEps: number,
	maxSplits: number,
	hitboxCell: number,
	worldCell: number,
	sweepDt: number,
	defaultCastShape: SweptCollisionModule.CastShape?,
	defaultCastSize: vector?
): buffer
	local b = buffer.create(HEADER_BYTES)
	buffer.writef64(b, 0, tickId)
	buffer.writef64(b, 8, dt)
	buffer.writef64(b, 16, now)
	buffer.writef64(b, 24, pierceCap)
	buffer.writef64(b, 32, ricochetCap)
	buffer.writef64(b, 40, reentryEpsilon)
	buffer.writef64(b, 48, projRadius)
	buffer.writef64(b, 56, maxChord)
	buffer.writef64(b, 64, sagEps)
	buffer.writef64(b, 72, maxSplits)
	buffer.writef64(b, 80, hitboxCell)
	buffer.writef64(b, 88, worldCell)
	buffer.writef64(b, 96, sweepDt)
	buffer.writef64(b, 104, shapeToId(defaultCastShape, projRadius, defaultCastSize))
	buffer.writef64(b, 112, if defaultCastSize ~= nil then defaultCastSize.x else 0)
	buffer.writef64(b, 120, if defaultCastSize ~= nil then defaultCastSize.y else 0)
	buffer.writef64(b, 128, if defaultCastSize ~= nil then defaultCastSize.z else 0)
	buffer.writef64(b, 136, VERSION)
	return b
end

function Codec.applyHeader(
	hdr: buffer,
	stepper: StepperModule.Stepper,
	hitboxGrid: HitboxGridModule.HitboxGrid,
	worldGrid: WorldGridModule.WorldGrid
): number
	assertHeader(hdr)
	local hbCell = buffer.readf64(hdr, 80)
	local wCell = buffer.readf64(hdr, 88)
	assert(hbCell > 0 and hbCell < math.huge and wCell > 0 and wCell < math.huge, "ParallelCodec: invalid cell size")
	local projRad = buffer.readf64(hdr, 48)
	local shapeId = buffer.readf64(hdr, 104)
	local sx = buffer.readf64(hdr, 112)
	local sy = buffer.readf64(hdr, 120)
	local sz = buffer.readf64(hdr, 128)
	assert(projRad >= 0 and projRad < math.huge and isSizeComponent(sx) and isSizeComponent(sy) and isSizeComponent(sz), "ParallelCodec: invalid cast radius or size")
	local hasSize = math.abs(sx) > 0 or math.abs(sy) > 0 or math.abs(sz) > 0
	local sizeVec: vector? = if hasSize then vector.create(sx, sy, sz) else nil
	local shape: SweptCollisionModule.CastShape = (Types.CastShapeName[shapeId :: any] :: any) :: SweptCollisionModule.CastShape
	assert(shapeId == 1 or shapeId == 2 or shapeId == 3, "ParallelCodec: invalid cast shape")
	assert(shape ~= "Blockcast" or sizeVec ~= nil, "ParallelCodec: invalid cast shape")
	stepper.maxChordLength = buffer.readf64(hdr, 56)
	stepper.sagittaEpsilon = buffer.readf64(hdr, 64)
	stepper.maxSplits = buffer.readf64(hdr, 72)
	if hitboxGrid.cellSize ~= hbCell then
		hitboxGrid.cellSize = hbCell
		hitboxGrid.invCellSize = 1 / hbCell
	end
	if worldGrid.cellSize ~= wCell then
		worldGrid.cellSize = wCell
		worldGrid.invCellSize = 1 / wCell
	end
	stepper.defaultCastSize = sizeVec
	stepper.defaultCastShape = shape
	return buffer.readf64(hdr, 96)
end

function Codec.packJobs(
	entityStore: EntityStoreModule.EntityStore,
	fromDense: number,
	toDense: number,
	tPrev: number,
	tCurr: number,
	castShape: SweptCollisionModule.CastShape?,
	castSize: vector?,
	projRadius: number
): (buffer?, number)
	local cap = toDense - fromDense
	if cap <= 0 then
		return nil, 0
	end
	local out = buffer.create(cap * JOB_STRIDE)
	local denseBuf = entityStore.denseActive
	local t0Buf = entityStore.t0
	local tEndBuf = entityStore.tEnd
	local pos0XBuf = entityStore.pos0X
	local pos0YBuf = entityStore.pos0Y
	local pos0ZBuf = entityStore.pos0Z
	local vel0XBuf = entityStore.vel0X
	local vel0YBuf = entityStore.vel0Y
	local vel0ZBuf = entityStore.vel0Z
	local dragBuf = entityStore.drag
	local gravXBuf = entityStore.gravX
	local gravYBuf = entityStore.gravY
	local gravZBuf = entityStore.gravZ
	local flagsBuf = entityStore.flags
	local genBuf = entityStore.gen
	local lastHitBuf = entityStore.lastHitTarget

	local n = 0
	for d = fromDense, toDense - 1 do
		local slot = buffer.readu32(denseBuf, d * 4)
		local off8 = slot * 8
		local off4 = slot * 4
		local startTime = buffer.readf64(t0Buf, off8)
		local endTime = buffer.readf64(tEndBuf, off8)
		if tCurr > startTime and tPrev < endTime then
			local segStart = if tPrev > startTime then tPrev else startTime
			local segEnd = if tCurr < endTime then tCurr else endTime
			if segEnd > segStart then
				local o = n * JOB_STRIDE
				local size: vector? = entityStore.castSizes[slot] or castSize
				local shapeId = shapeToId((entityStore.castShapes[slot] or castShape) :: SweptCollisionModule.CastShape?, projRadius, size)
				local sx = if size ~= nil then size.x else 0
				local sy = if size ~= nil then size.y else 0
				local sz = if size ~= nil then size.z else 0
				buffer.writeu32(out, o, slot)
				buffer.writeu32(out, o + 4, buffer.readu32(genBuf, off4))
				buffer.writeu32(out, o + 8, buffer.readu32(lastHitBuf, off4))
				buffer.writeu16(out, o + 12, buffer.readu16(flagsBuf, slot * 2))
				buffer.writeu8(out, o + 14, shapeId)
				buffer.writeu8(out, o + 15, VERSION)
				buffer.writef64(out, o + 16, startTime)
				buffer.writef64(out, o + 24, segStart)
				buffer.writef64(out, o + 32, segEnd)
				buffer.writef64(out, o + 40, buffer.readf64(pos0XBuf, off8))
				buffer.writef64(out, o + 48, buffer.readf64(pos0YBuf, off8))
				buffer.writef64(out, o + 56, buffer.readf64(pos0ZBuf, off8))
				buffer.writef64(out, o + 64, buffer.readf64(vel0XBuf, off8))
				buffer.writef64(out, o + 72, buffer.readf64(vel0YBuf, off8))
				buffer.writef64(out, o + 80, buffer.readf64(vel0ZBuf, off8))
				buffer.writef32(out, o + 88, buffer.readf32(dragBuf, off4))
				buffer.writef32(out, o + 92, buffer.readf32(gravXBuf, off4))
				buffer.writef32(out, o + 96, buffer.readf32(gravYBuf, off4))
				buffer.writef32(out, o + 100, buffer.readf32(gravZBuf, off4))
				buffer.writef32(out, o + 104, sx)
				buffer.writef32(out, o + 108, sy)
				buffer.writef32(out, o + 112, sz)
				n += 1
			end
		end
	end

	if n == 0 then
		return nil, 0
	end
	if n == cap then
		return out, n
	end
	local trimmed = buffer.create(n * JOB_STRIDE)
	buffer.copy(trimmed, 0, out, 0, n * JOB_STRIDE)
	return trimmed, n
end

function Codec.newJobScratch(): JobScratch
	local job: { [string]: any } = {
		batchId = 0,
		tickId = 0,
		dt = 0,
		now = 0,
		pierceCap = 0,
		ricochetCap = 0,
		reentryEpsilon = 0,
	}
	for i = 1, #ARRAY_KEYS do
		job[ARRAY_KEYS[i]] = {}
	end
	return { prevN = 0, job = job :: StepperModule.WorkerBatchJob }
end

function Codec.decodeJob(
	scratch: JobScratch,
	buf: buffer,
	n: number,
	hdr: buffer
): StepperModule.WorkerBatchJob
	assertHeader(hdr)
	assert(buffer.len(buf) == n * JOB_STRIDE, "ParallelCodec: job buffer length mismatch")
	local job: any = scratch.job
	job.tickId = buffer.readf64(hdr, 0)
	job.dt = buffer.readf64(hdr, 8)
	job.now = buffer.readf64(hdr, 16)
	job.pierceCap = buffer.readf64(hdr, 24)
	job.ricochetCap = buffer.readf64(hdr, 32)
	job.reentryEpsilon = buffer.readf64(hdr, 40)
	local projRad = buffer.readf64(hdr, 48)

	local slots: { number } = job.slots
	local gens: { number } = job.gens
	local startXs: { number } = job.startXs
	local startYs: { number } = job.startYs
	local startZs: { number } = job.startZs
	local endXs: { number } = job.endXs
	local endYs: { number } = job.endYs
	local endZs: { number } = job.endZs
	local tStarts: { number } = job.tStarts
	local tEnds: { number } = job.tEnds
	local flagsList: { number } = job.flagsList
	local projRadii: { number } = job.projRadii
	local castShapes: { any } = job.castShapes
	local castSizes: { vector? } = job.castSizes
	local ignoreTargets: { number } = job.ignoreTargets
	local hasDynamicList: { boolean } = job.hasDynamicList
	local baseXs: { number } = job.baseXs
	local baseYs: { number } = job.baseYs
	local baseZs: { number } = job.baseZs
	local velXs: { number } = job.velXs
	local velYs: { number } = job.velYs
	local velZs: { number } = job.velZs
	local drags: { number } = job.drags
	local gravXs: { number } = job.gravXs
	local gravYs: { number } = job.gravYs
	local gravZs: { number } = job.gravZs
	local tBases: { number } = job.tBases

	for i = 1, n do
		local o = (i - 1) * JOB_STRIDE
		local flags = buffer.readu16(buf, o + 12)
		assert(buffer.readu8(buf, o + 15) == VERSION, "ParallelCodec: job record version mismatch")
		local sx = buffer.readf32(buf, o + 104)
		local sy = buffer.readf32(buf, o + 108)
		local sz = buffer.readf32(buf, o + 112)
		assert(isSizeComponent(sx) and isSizeComponent(sy) and isSizeComponent(sz), "ParallelCodec: invalid cast size")
		local hasBox = math.abs(sx) > 0 or math.abs(sy) > 0 or math.abs(sz) > 0
		local sizeVec: vector? = if hasBox then vector.create(sx, sy, sz) else nil
		local shapeId = buffer.readu8(buf, o + 14)
		local resolvedShape: SweptCollisionModule.CastShape = (Types.CastShapeName[shapeId :: any] :: any) :: SweptCollisionModule.CastShape
		assert(shapeId == 1 or shapeId == 2 or shapeId == 3, "ParallelCodec: invalid cast shape")
		assert(resolvedShape ~= "Blockcast" or sizeVec ~= nil, "ParallelCodec: invalid cast shape")

		local tBase = buffer.readf64(buf, o + 16)
		local tStart = buffer.readf64(buf, o + 24)
		local tEnd = buffer.readf64(buf, o + 32)
		local x0 = buffer.readf64(buf, o + 40)
		local y0 = buffer.readf64(buf, o + 48)
		local z0 = buffer.readf64(buf, o + 56)
		local vx0 = buffer.readf64(buf, o + 64)
		local vy0 = buffer.readf64(buf, o + 72)
		local vz0 = buffer.readf64(buf, o + 80)
		local k = buffer.readf32(buf, o + 88)
		local gx = buffer.readf32(buf, o + 92)
		local gy = buffer.readf32(buf, o + 96)
		local gz = buffer.readf32(buf, o + 100)
		local pA = ClosedFormLTI.evalPos(x0, y0, z0, vx0, vy0, vz0, gx, gy, gz, k, tStart - tBase)
		local pB = ClosedFormLTI.evalPos(x0, y0, z0, vx0, vy0, vz0, gx, gy, gz, k, tEnd - tBase)

		slots[i] = buffer.readu32(buf, o)
		gens[i] = buffer.readu32(buf, o + 4)
		ignoreTargets[i] = buffer.readu32(buf, o + 8)
		flagsList[i] = flags
		hasDynamicList[i] = bit32.band(flags, Types.FlagBits.DYNAMIC_WORLD) ~= 0
		projRadii[i] = projRad
		castShapes[i] = resolvedShape
		castSizes[i] = sizeVec
		tStarts[i] = tStart
		tEnds[i] = tEnd
		tBases[i] = tBase
		startXs[i] = pA.x
		startYs[i] = pA.y
		startZs[i] = pA.z
		endXs[i] = pB.x
		endYs[i] = pB.y
		endZs[i] = pB.z
		baseXs[i] = x0
		baseYs[i] = y0
		baseZs[i] = z0
		velXs[i] = vx0
		velYs[i] = vy0
		velZs[i] = vz0
		drags[i] = k
		gravXs[i] = gx
		gravYs[i] = gy
		gravZs[i] = gz
	end

	for i = n + 1, scratch.prevN do
		for kIdx = 1, #ARRAY_KEYS do
			local arr = job[ARRAY_KEYS[kIdx]]
			if type(arr) == "table" then
				arr[i] = nil
			end
		end
	end
	scratch.prevN = n
	return scratch.job
end

function Codec.packHitboxes(hitboxGrid: HitboxGridModule.HitboxGrid): (buffer, number)
	local count = 0
	for _ in hitboxGrid.records do
		count += 1
	end
	local out = buffer.create(count * HITBOX_STRIDE)
	local i = 0
	for _, rec in hitboxGrid.records do
		local o = i * HITBOX_STRIDE
		local c = rec.center
		local a = rec.axisEnd
		local v = rec.velocity
		buffer.writeu32(out, o, rec.id)
		buffer.writeu32(out, o + 4, if rec.kind == "Capsule" then 1 else 0)
		buffer.writef64(out, o + 8, rec.radius)
		buffer.writef64(out, o + 16, c.x)
		buffer.writef64(out, o + 24, c.y)
		buffer.writef64(out, o + 32, c.z)
		buffer.writef64(out, o + 40, a.x)
		buffer.writef64(out, o + 48, a.y)
		buffer.writef64(out, o + 56, a.z)
		buffer.writef64(out, o + 64, v.x)
		buffer.writef64(out, o + 72, v.y)
		buffer.writef64(out, o + 80, v.z)
		buffer.writeu32(out, o + 88, rec.lastSeenTick)
		buffer.writeu32(out, o + 92, 0)
		i += 1
	end
	return out, count
end

function Codec.unpackHitboxes(
	buf: buffer,
	count: number,
	hitboxGrid: HitboxGridModule.HitboxGrid,
	recordPool: { any }
): ()
	local records: any = hitboxGrid.records
	table.clear(records)
	for i = 1, count do
		local o = (i - 1) * HITBOX_STRIDE
		local rec: any = recordPool[i]
		if rec == nil then
			rec = {
				id = 0,
				kind = "Sphere",
				center = vector.zero,
				axisEnd = vector.zero,
				radius = 0,
				velocity = vector.zero,
				lastSeenTick = 0,
			}
			recordPool[i] = rec
		end
		rec.id = buffer.readu32(buf, o)
		rec.kind = if buffer.readu32(buf, o + 4) == 1 then "Capsule" else "Sphere"
		rec.radius = buffer.readf64(buf, o + 8)
		rec.center = vector.create(buffer.readf64(buf, o + 16), buffer.readf64(buf, o + 24), buffer.readf64(buf, o + 32))
		rec.axisEnd = vector.create(buffer.readf64(buf, o + 40), buffer.readf64(buf, o + 48), buffer.readf64(buf, o + 56))
		rec.velocity = vector.create(buffer.readf64(buf, o + 64), buffer.readf64(buf, o + 72), buffer.readf64(buf, o + 80))
		rec.lastSeenTick = buffer.readu32(buf, o + 88)
		records[rec.id] = rec
	end
end

function Codec.packStatic(worldGrid: WorldGridModule.WorldGrid): buffer
	local count = 0
	for _ in worldGrid.occupiedCells do
		count += 1
	end
	local out = buffer.create(count * 4)
	local i = 0
	for key in worldGrid.occupiedCells do
		buffer.writeu32(out, i * 4, key)
		i += 1
	end
	return out
end

function Codec.applyStatic(buf: buffer, worldGrid: WorldGridModule.WorldGrid): ()
	local occupied = worldGrid.occupiedCells
	table.clear(occupied)
	for i = 0, buffer.len(buf) // 4 - 1 do
		occupied[buffer.readu32(buf, i * 4)] = true
	end
end

function Codec.applyFilter(filter: { Instance }, worldGrid: WorldGridModule.WorldGrid): ()
	table.clear(worldGrid.dynamicInstances)
	table.clear(worldGrid.dynamicSet)
	local n = 0
	for _, inst in filter do
		n += 1
		worldGrid.dynamicInstances[n] = inst
		worldGrid.dynamicSet[inst] = true
	end
end

function Codec.packResults(outputs: { StepperModule.SlotStepOutput }): buffer
	local recCount = 0
	local hitCount = 0
	for i = 1, #outputs do
		local item = outputs[i]
		local h = #item.hits
		assert(h <= MAX_U16 and item.pierceUsed <= MAX_U16 and item.ricochetUsed <= MAX_U16, "ParallelCodec: result counter exceeds u16")
		if h > 0 or item.rebased == true or item.expired then
			recCount += 1
			hitCount += h
		end
	end

	local out = buffer.create(RESULT_HEADER + recCount * RESULT_STRIDE + hitCount * HIT_STRIDE)
	buffer.writeu32(out, 0, recCount)
	buffer.writeu32(out, 4, hitCount)
	buffer.writeu32(out, 8, VERSION)
	if recCount == 0 then
		return out
	end

	local hitBase = RESULT_HEADER + recCount * RESULT_STRIDE
	local r = 0
	local hIdx = 0
	for i = 1, #outputs do
		local item = outputs[i]
		local hits = item.hits
		local h = #hits
		if h > 0 or item.rebased == true or item.expired then
			local o = RESULT_HEADER + r * RESULT_STRIDE
			buffer.writeu32(out, o, item.slot)
			buffer.writeu32(out, o + 4, item.gen)
			local bits = 0
			if item.expired then
				bits += 1
			end
			if item.terminated == true then
				bits += 4
			end
			if item.rebased == true then
				bits += 2
				buffer.writef64(out, o + 16, item.baseX :: number)
				buffer.writef64(out, o + 24, item.baseY :: number)
				buffer.writef64(out, o + 32, item.baseZ :: number)
				buffer.writef64(out, o + 40, item.velX :: number)
				buffer.writef64(out, o + 48, item.velY :: number)
				buffer.writef64(out, o + 56, item.velZ :: number)
				buffer.writef64(out, o + 64, item.tBase :: number)
			end
			if item.settled then
				bits += 8
			end
			buffer.writeu8(out, o + 8, bits)
			buffer.writeu16(out, o + 10, math.max(0, item.pierceUsed))
			buffer.writeu16(out, o + 12, math.max(0, item.ricochetUsed))
			buffer.writeu16(out, o + 14, h)
			for j = 1, h do
				local hc = hits[j]
				local ho = hitBase + hIdx * HIT_STRIDE
				local kindId = hitKindToId(hc.hitKind)
				assert(kindId ~= 0, "ParallelCodec: unknown hit kind")
				buffer.writeu32(out, ho, kindId)
				buffer.writeu32(out, ho + 4, hc.targetId)
				buffer.writef64(out, ho + 8, hc.tHit)
				buffer.writef64(out, ho + 16, hc.distanceSq)
				buffer.writef64(out, ho + 24, hc.position.x)
				buffer.writef64(out, ho + 32, hc.position.y)
				buffer.writef64(out, ho + 40, hc.position.z)
				buffer.writef64(out, ho + 48, hc.normal.x)
				buffer.writef64(out, ho + 56, hc.normal.y)
				buffer.writef64(out, ho + 64, hc.normal.z)
				hIdx += 1
			end
			r += 1
		end
	end
	return out
end

function Codec.unpackResults(
	buf: buffer,
	itemPool: { any }
): { any }?
	local function reject(reason: string): nil
		warn(`ParallelCodec: rejected result buffer ({buffer.len(buf)} bytes): {reason}`)
		return nil
	end
	if buffer.len(buf) < RESULT_HEADER or buffer.readu32(buf, 8) ~= VERSION then
		return reject("bad version or length")
	end
	local recCount = buffer.readu32(buf, 0)
	local hitCount = buffer.readu32(buf, 4)
	if buffer.len(buf) ~= RESULT_HEADER + recCount * RESULT_STRIDE + hitCount * HIT_STRIDE then
		return reject("bad length")
	end
	local total = 0
	for i = 1, recCount do
		total += buffer.readu16(buf, RESULT_HEADER + (i - 1) * RESULT_STRIDE + 14)
	end
	if total ~= hitCount then
		return reject("hit count mismatch")
	end
	local results: { any } = {}
	local hitBase = RESULT_HEADER + recCount * RESULT_STRIDE
	local hIdx = 0
	for i = 1, recCount do
		local o = RESULT_HEADER + (i - 1) * RESULT_STRIDE
		local item: any = itemPool[i]
		if item == nil then
			item = {
				slot = 0,
				gen = 0,
				endX = 0,
				endY = 0,
				endZ = 0,
				expired = false,
				settled = false,
				hits = EMPTY_HITS,
				pierceUsed = 0,
				ricochetUsed = 0,
				rebased = false,
				baseX = 0,
				baseY = 0,
				baseZ = 0,
				velX = 0,
				velY = 0,
				velZ = 0,
				tBase = 0,
			}
			itemPool[i] = item
		end
		local bits = buffer.readu8(buf, o + 8)
		item.slot = buffer.readu32(buf, o)
		item.gen = buffer.readu32(buf, o + 4)
		item.expired = bit32.band(bits, 1) ~= 0
		item.settled = bit32.band(bits, 8) ~= 0
		item.terminated = bit32.band(bits, 4) ~= 0
		item.pierceUsed = buffer.readu16(buf, o + 10)
		item.ricochetUsed = buffer.readu16(buf, o + 12)
		if bit32.band(bits, 2) ~= 0 then
			item.rebased = true
			item.baseX = buffer.readf64(buf, o + 16)
			item.baseY = buffer.readf64(buf, o + 24)
			item.baseZ = buffer.readf64(buf, o + 32)
			item.velX = buffer.readf64(buf, o + 40)
			item.velY = buffer.readf64(buf, o + 48)
			item.velZ = buffer.readf64(buf, o + 56)
			item.tBase = buffer.readf64(buf, o + 64)
			item.endX = item.baseX
			item.endY = item.baseY
			item.endZ = item.baseZ
		else
			item.rebased = false
			item.baseX = 0
			item.baseY = 0
			item.baseZ = 0
			item.velX = 0
			item.velY = 0
			item.velZ = 0
			item.tBase = 0
			item.endX = 0
			item.endY = 0
			item.endZ = 0
		end

		local h = buffer.readu16(buf, o + 14)
		if h == 0 then
			item.hits = EMPTY_HITS
		else
			local hits: { Types.HitCandidate } = {} :: { Types.HitCandidate }
			for j = 1, h do
				local ho = hitBase + hIdx * HIT_STRIDE
				local kindName: Types.HitKind? = HIT_KIND_NAMES[buffer.readu32(buf, ho)]
				if kindName == nil then
					return reject("unknown hit kind")
				end
				hits[j] = {
					tHit = buffer.readf64(buf, ho + 8),
					distanceSq = buffer.readf64(buf, ho + 16),
					hitKind = kindName,
					targetId = buffer.readu32(buf, ho + 4),
					position = vector.create(buffer.readf64(buf, ho + 24), buffer.readf64(buf, ho + 32), buffer.readf64(buf, ho + 40)),
					normal = vector.create(buffer.readf64(buf, ho + 48), buffer.readf64(buf, ho + 56), buffer.readf64(buf, ho + 64)),
				}
				hIdx += 1
			end
			item.hits = hits
		end
		results[i] = item
	end
	return results
end

return Codec