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

    BallisticCast facade (v5).
]]

local Types = require(script.Parent.Types)
local FixedPoint = require(script.Parent.Math.FixedPoint)
local ClosedFormLTI = require(script.Parent.Math.ClosedFormLTI)
local EntityStoreModule = require(script.Parent.Core.EntityStore)
local HitboxGridModule = require(script.Parent.Core.HitboxGrid)
local HitHistoryModule = require(script.Parent.Core.HitHistory)
local WorldGridModule = require(script.Parent.Core.WorldGrid)
local SweptCollisionModule = require(script.Parent.Pipeline.SweptCollision)
local StepperModule = require(script.Parent.Pipeline.Stepper)
local WireCodec = require(script.Parent.Net.WireCodec)
local BulkRendererModule = require(script.Parent.Render.BulkRenderer)

type DebugSink = {
	logHit: (id: number, winner: string, reason: string, hitKind: string, phase: string, isError: boolean) -> (),
	logResync: (id: number, clientPos: vector, serverPos: vector, isError: boolean) -> (),
}

local function resolveDebug(): DebugSink?
	local parent = script.Parent
	local mod = if parent ~= nil then parent:FindFirstChild("Debug") else nil
	if mod ~= nil and mod:IsA("ModuleScript") then
		return require(mod) :: DebugSink
	end
	return nil
end

local DebugModule: DebugSink? = resolveDebug()

local function isFiniteNumber(x: number?): boolean
	return x ~= nil and x == x and math.abs(x) < math.huge
end

local function isFiniteVec3(x: number, y: number, z: number): boolean
	return isFiniteNumber(x) and isFiniteNumber(y) and isFiniteNumber(z)
end

local MAX_RESYNC_DESYNC_SEC = 0.5
local MAX_ABS_TIMESTAMP = 1e9
-- Bounded below ~2,097,151 studs so coordinates stay within FixedPoint's i32 @ 1/1024-stud
-- representation across buildSpawnBatchWire, applySpawnBatchWire, and makeHitClaimWire.
local MAX_ABS_COORD = 2e6
local RESYNC_MIN_INTERVAL_SEC = 0.05
local REWIND_WINDOW_SEC = 0.25
local REWIND_SLACK = 0.5
local EXP_DRIFT_BASE_STUDS = 0.01 -- Dedicated numerical tolerance for cross-CPU math.exp SIMD variance
local EXP_DRIFT_MAX_STUDS = 0.1
local GEN_RADIX = 4294967296 -- 2^32, matching EntityStore's 32-bit generation wrap
local MAX_EXACT_SAFE_INT = 9007199254740991 -- 2^53 - 1 (IEEE-754 exact integer limit)
local CLIENT_SAFE_FLAGS_MASK = bit32.bor(
	Types.FlagBits.VISIBLE,
	Types.FlagBits.DYNAMIC_WORLD
)

local function isValidKinematicsVec(v: vector?): boolean
	if v == nil then
		return false
	end
	local x, y, z = v.x, v.y, v.z
	if not isFiniteVec3(x, y, z) then
		return false
	end
	return math.abs(x) <= MAX_ABS_COORD and math.abs(y) <= MAX_ABS_COORD and math.abs(z) <= MAX_ABS_COORD
end

local function estimateExpDriftTolerance(drag: number, elapsed: number): number
	if drag <= 1e-9 or elapsed <= 0 then
		return EXP_DRIFT_BASE_STUDS
	end
	-- Condition number of exp(-k*t) scales with |k*t|; keep a bounded, non-consuming margin
	-- so SIMD exp rounding differences don't silently erode rewindSlack.
	local dampingFactor = math.min(math.abs(drag * elapsed), 16)
	local scaled = EXP_DRIFT_BASE_STUDS * (1 + 0.15 * dampingFactor)
	return math.clamp(scaled, EXP_DRIFT_BASE_STUDS, EXP_DRIFT_MAX_STUDS)
end

export type SpawnParams = {
	position: vector,
	velocity: vector,
	drag: number?,
	gravity: vector?,
	lifetime: number?,
	startTime: number?,
	flags: number?,
	castShape: SweptCollisionModule.CastShape?,
	castSize: vector?,
	localId: number?,
	ownerUserId: number?,
}

export type BallisticCastEngine = {
	entityStore: EntityStoreModule.EntityStore,
	hitboxGrid: HitboxGridModule.HitboxGrid,
	hitHistory: HitHistoryModule.HitHistory,
	worldGrid: WorldGridModule.WorldGrid,
	collision: SweptCollisionModule.SweptCollision,
	scheduler: StepperModule.Stepper,
	renderer: BulkRendererModule.BulkRenderer?,
	codec: typeof(WireCodec),
	nextEntityId: number,
	spawn: (params: SpawnParams) -> Types.ProjectileHandle?,
	despawn: (handle: Types.ProjectileHandle) -> boolean,
	isAlive: (handle: Types.ProjectileHandle) -> boolean,
	positionAt: (handle: Types.ProjectileHandle, timestamp: number?) -> vector?,
	step: (
		dt: number,
		onHit: ((handle: Types.ProjectileHandle, hit: Types.HitCandidate) -> ())?,
		onExpire: ((handle: Types.ProjectileHandle) -> ())?,
		raycastFn: ((origin: vector, direction: vector, radius: number, filter: { Instance }, castShape: SweptCollisionModule.CastShape?, castSize: vector?) -> RaycastResult?)?
	) -> number,
	render: (timestamp: number?) -> number,
	buildSpawnBatchWire: (entries: { { handle: Types.ProjectileHandle, params: SpawnParams } }, batchT0: number?) -> Types.SpawnBatchWire,
	applySpawnBatchWire: (batch: Types.SpawnBatchWire) -> number,
	makeHitClaimWire: (handle: Types.ProjectileHandle, hit: Types.HitCandidate) -> Types.HitClaimWire,
	confirmHitClaim: (claim: Types.HitClaimWire, requestingPlayer: Player?) -> Types.HitConfirmWire?,
	applyResyncWire: (resync: Types.ResyncWire, requestingPlayer: Player?, localId: number?) -> boolean,
}

local BallisticCast = {}

local function defaultGravity(): vector
	return vector.create(0, -workspace.Gravity, 0)
end

export type BallisticCastConfig = {
	capacity: number?,
	hitboxCellSize: number?,
	worldCellSize: number?,
	useActors: boolean?,
	enableRenderer: boolean?,
	renderContainer: Instance?,
	renderTemplate: BasePart?,
	renderOptions: BulkRendererModule.RenderOptions?,
	maxChordLength: number?,
	sagittaEpsilon: number?,
	maxSplits: number?,
	pierceCap: number?,
	ricochetCap: number?,
	reentryEpsilon: number?,
	defaultProjRadius: number?,
	defaultCastShape: SweptCollisionModule.CastShape?,
	defaultCastSize: vector?,
	initialTime: number?,
	maxResyncDesyncSec: number?,
	resyncMinIntervalSec: number?,
	rewindWindowSec: number?,
	rewindSlack: number?,
}

function BallisticCast.new(config: BallisticCastConfig?): BallisticCastEngine
	local cfg: BallisticCastConfig = config or {}
	local cap = if cfg.capacity ~= nil and cfg.capacity > 0 then cfg.capacity else 10240
	local hitboxCell = if cfg.hitboxCellSize ~= nil then cfg.hitboxCellSize else 16
	local worldCell = if cfg.worldCellSize ~= nil then cfg.worldCellSize else 32
	local startClock = if cfg.initialTime ~= nil and isFiniteNumber(cfg.initialTime) then cfg.initialTime else os.clock()
	local maxDesync = if cfg.maxResyncDesyncSec ~= nil and isFiniteNumber(cfg.maxResyncDesyncSec) and cfg.maxResyncDesyncSec > 0
		then cfg.maxResyncDesyncSec
		else MAX_RESYNC_DESYNC_SEC
	local minResyncInterval = if cfg.resyncMinIntervalSec ~= nil and isFiniteNumber(cfg.resyncMinIntervalSec) and cfg.resyncMinIntervalSec >= 0
		then cfg.resyncMinIntervalSec
		else RESYNC_MIN_INTERVAL_SEC
	local rewindWindow = if cfg.rewindWindowSec ~= nil and isFiniteNumber(cfg.rewindWindowSec) and cfg.rewindWindowSec > 0
		then cfg.rewindWindowSec
		else REWIND_WINDOW_SEC
	local rewindSlack = if cfg.rewindSlack ~= nil and isFiniteNumber(cfg.rewindSlack) and cfg.rewindSlack >= 0
		then cfg.rewindSlack
		else REWIND_SLACK

	local entityStore = EntityStoreModule.new(cap)
	local hitboxGrid = HitboxGridModule.new(hitboxCell)
	local hitHistory = HitHistoryModule.new(rewindWindow)
	local worldGrid = WorldGridModule.new(worldCell)
	local collision = SweptCollisionModule.new()
	local scheduler = StepperModule.new({
		useActors = cfg.useActors,
		maxChordLength = cfg.maxChordLength,
		sagittaEpsilon = cfg.sagittaEpsilon,
		maxSplits = cfg.maxSplits,
		pierceCap = cfg.pierceCap,
		ricochetCap = cfg.ricochetCap,
		reentryEpsilon = cfg.reentryEpsilon,
		defaultProjRadius = cfg.defaultProjRadius,
		defaultCastShape = cfg.defaultCastShape,
		defaultCastSize = cfg.defaultCastSize,
		initialTime = startClock,
	})

	local renderer: BulkRendererModule.BulkRenderer? = nil
	if cfg.enableRenderer == true then
		renderer = BulkRendererModule.new(cfg.renderContainer, cfg.renderTemplate, cfg.renderOptions)
	end

	local handleToEntityId: { [number]: number } = {}
	local handleToLocalId: { [number]: number } = {}
	local handleOwnerUserId: { [number]: number } = {}
	local lastResyncByKey: { [number]: number } = {}
	local activeOnHit: ((handle: Types.ProjectileHandle, hit: Types.HitCandidate) -> ())? = nil
	local activeOnExpire: ((handle: Types.ProjectileHandle) -> ())? = nil

	local self: BallisticCastEngine = {
		entityStore = entityStore,
		hitboxGrid = hitboxGrid,
		hitHistory = hitHistory,
		worldGrid = worldGrid,
		collision = collision,
		scheduler = scheduler,
		renderer = renderer,
		codec = WireCodec,
		nextEntityId = 1,
		spawn = nil :: any,
		despawn = nil :: any,
		isAlive = nil :: any,
		positionAt = nil :: any,
		step = nil :: any,
		render = nil :: any,
		buildSpawnBatchWire = nil :: any,
		applySpawnBatchWire = nil :: any,
		makeHitClaimWire = nil :: any,
		confirmHitClaim = nil :: any,
		applyResyncWire = nil :: any,
	}

	local function packHandleKey(slot: number, gen: number): number
		local gMod = gen % GEN_RADIX
		local key = slot * GEN_RADIX + gMod
		if key > MAX_EXACT_SAFE_INT then
			-- Fallback hash mixing when slot exceeds 2^21 (IEEE-754 exact integer range for 32-bit gen).
			-- Note: modulo mixing is non-injective, so theoretical collisions across distinct (slot, gen)
			-- pairs exist here; assert in debug builds when DebugModule is active to surface large-slot pressure.
			if DebugModule ~= nil then
				assert(false, "packHandleKey overflow fallback engaged: slot exceeds exact safe integer range")
			end
			return (slot * 2654435761 + gMod) % MAX_EXACT_SAFE_INT
		end
		return key
	end

	local function releaseHandle(slot: number, gen: number): ()
		local key = packHandleKey(slot, gen)
		handleOwnerUserId[key] = nil
		lastResyncByKey[key] = nil
		local entityId = handleToEntityId[key]
		if entityId ~= nil then
			handleToEntityId[key] = nil
			entityStore.unbindServerSlot(entityId)
		end
		local localId = handleToLocalId[key]
		if localId ~= nil then
			handleToLocalId[key] = nil
			if entityId ~= nil and entityStore.localToServerId[localId] == entityId then
				entityStore.localToServerId[localId] = nil
			end
		end
		if renderer ~= nil then
			renderer.releasePart(BulkRendererModule.packKey(slot, gen))
		end
	end

	local function hitBridge(slot: number, gen: number, hit: Types.HitCandidate): ()
		if DebugModule ~= nil then
			local targetStr = tostring(hit.targetId)
			local kindStr = tostring(hit.hitKind)
			DebugModule.logHit(slot, targetStr, "candidate_selected", kindStr, "step", false)
		end
		local cb = activeOnHit
		if cb ~= nil then
			cb({ id = slot, gen = gen }, hit)
		end
	end

	local function expireBridge(slot: number, gen: number): ()
		releaseHandle(slot, gen)
		local cb = activeOnExpire
		if cb ~= nil then
			cb({ id = slot, gen = gen })
		end
	end

	self.spawn = function(params: SpawnParams): Types.ProjectileHandle?
		if not isValidKinematicsVec(params.position) or not isValidKinematicsVec(params.velocity) then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "invalid_spawn_kinematics", "none", "spawn", true)
			end
			return nil
		end

		local grav = if params.gravity ~= nil then params.gravity else defaultGravity()
		if not isValidKinematicsVec(grav) then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "invalid_spawn_gravity", "none", "spawn", true)
			end
			return nil
		end

		local allocSlot, allocGen = entityStore.alloc()
		if allocSlot == nil or allocGen == nil then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "entity_store_full", "none", "spawn", true)
			end
			return nil
		end
		local slot: number = allocSlot
		local gen: number = allocGen

		local tStart = if params.startTime ~= nil and isFiniteNumber(params.startTime) then params.startTime else scheduler.now
		local life = if params.lifetime ~= nil and isFiniteNumber(params.lifetime) and params.lifetime > 0 then params.lifetime else 5
		local tEnd = tStart + life
		local dragK = if params.drag ~= nil and isFiniteNumber(params.drag) then params.drag else 0
		local flagsVal = if params.flags ~= nil then params.flags else Types.FlagBits.VISIBLE

		if not isFiniteNumber(tStart) or not isFiniteNumber(tEnd) or not isFiniteNumber(dragK) then
			entityStore.free(slot, gen)
			if DebugModule ~= nil then
				DebugModule.logHit(slot, "none", "non_finite_spawn_scalars", "none", "spawn", true)
			end
			return nil
		end

		entityStore.writeState(
			slot,
			params.position.x,
			params.position.y,
			params.position.z,
			params.velocity.x,
			params.velocity.y,
			params.velocity.z,
			tStart,
			tEnd,
			dragK,
			grav.x,
			grav.y,
			grav.z,
			flagsVal
		)

		if params.castShape ~= nil then
			scheduler.defaultCastShape = params.castShape
		end
		if params.castSize ~= nil then
			scheduler.defaultCastSize = params.castSize
		end

		local entityId = self.nextEntityId
		self.nextEntityId += 1
		local key = packHandleKey(slot, gen)
		handleToEntityId[key] = entityId
		entityStore.bindServerSlot(entityId, slot)
		if params.localId ~= nil then
			handleToLocalId[key] = params.localId
			entityStore.bindLocalToServer(params.localId, entityId)
		end
		if params.ownerUserId ~= nil then
			handleOwnerUserId[key] = params.ownerUserId
		end

		return {
			id = slot,
			gen = gen,
		}
	end

	self.despawn = function(handle: Types.ProjectileHandle): boolean
		if not entityStore.free(handle.id, handle.gen) then
			return false
		end
		releaseHandle(handle.id, handle.gen)
		return true
	end

	self.isAlive = function(handle: Types.ProjectileHandle): boolean
		return entityStore.isAlive(handle.id, handle.gen)
	end

	self.positionAt = function(handle: Types.ProjectileHandle, timestamp: number?): vector?
		if not entityStore.isAlive(handle.id, handle.gen) then
			return nil
		end
		local tQuery = if timestamp ~= nil and isFiniteNumber(timestamp) then timestamp else scheduler.now
		local off8 = handle.id * 8
		local off4 = handle.id * 4
		local tStart = buffer.readf64(entityStore.t0, off8)
		local elapsed = tQuery - tStart
		if elapsed < 0 then
			elapsed = 0
		end
		return ClosedFormLTI.evalPos(
			buffer.readf64(entityStore.pos0X, off8),
			buffer.readf64(entityStore.pos0Y, off8),
			buffer.readf64(entityStore.pos0Z, off8),
			buffer.readf64(entityStore.vel0X, off8),
			buffer.readf64(entityStore.vel0Y, off8),
			buffer.readf64(entityStore.vel0Z, off8),
			buffer.readf32(entityStore.gravX, off4),
			buffer.readf32(entityStore.gravY, off4),
			buffer.readf32(entityStore.gravZ, off4),
			buffer.readf32(entityStore.drag, off4),
			elapsed
		)
	end

	self.step = function(
		dt: number,
		onHit: ((handle: Types.ProjectileHandle, hit: Types.HitCandidate) -> ())?,
		onExpire: ((handle: Types.ProjectileHandle) -> ())?,
		raycastFn: ((origin: vector, direction: vector, radius: number, filter: { Instance }, castShape: SweptCollisionModule.CastShape?, castSize: vector?) -> RaycastResult?)?
	): number
		local prevOnHit = activeOnHit
		local prevOnExpire = activeOnExpire
		activeOnHit = onHit
		activeOnExpire = onExpire
		local adaptedRaycast: SweptCollisionModule.RaycastHook? = if raycastFn ~= nil
			then function(origin: vector, direction: vector, filter: { Instance }, castShape: SweptCollisionModule.CastShape?, castSize: vector?): RaycastResult?
				return raycastFn(origin, direction, scheduler.defaultProjRadius, filter, castShape, castSize)
			end
			else nil
		-- Note: stepWithActors runs on parallel worker threads and does not accept a custom raycastFn;
		-- passing raycastFn falls back to stepSerial for thread-safe serial execution.
		local processed = if scheduler.pool ~= nil and adaptedRaycast == nil
			then scheduler.stepWithActors(
				entityStore,
				hitboxGrid,
				worldGrid,
				collision,
				dt,
				hitBridge,
				expireBridge,
				nil,
				releaseHandle
			)
			else scheduler.stepSerial(
				entityStore,
				hitboxGrid,
				worldGrid,
				collision,
				dt,
				hitBridge,
				expireBridge,
				adaptedRaycast,
				releaseHandle
			)
		activeOnHit = prevOnHit
		activeOnExpire = prevOnExpire
		return processed
	end

	self.render = function(timestamp: number?): number
		if renderer == nil then
			return 0
		end
		local tNow = if timestamp ~= nil and isFiniteNumber(timestamp) then timestamp else scheduler.now
		return renderer.syncFromEntityStore(entityStore, tNow)
	end

	-- Wire serialization below relies on FixedPoint's i32 @ 1/1024-stud encoding ceiling.
	self.buildSpawnBatchWire = function(
		entries: { { handle: Types.ProjectileHandle, params: SpawnParams } },
		batchT0: number?
	): Types.SpawnBatchWire
		local tBase = if batchT0 ~= nil and isFiniteNumber(batchT0) then batchT0 else scheduler.now
		local entryCount = #entries
		local wireEntries: { Types.SpawnEntryWire } = table.create(entryCount, nil :: any)

		for i = 1, entryCount do
			local item = entries[i]
			local p = item.params
			local pqx, pqy, pqz = FixedPoint.quantizeVec3I32(p.position)
			local vqx, vqy, vqz = FixedPoint.quantizeVec3I32(p.velocity)
			local tItem = if p.startTime ~= nil and isFiniteNumber(p.startTime) then p.startTime else tBase
			local offsetSec = tItem - tBase
			local lifeSec = if p.lifetime ~= nil and isFiniteNumber(p.lifetime) then p.lifetime else 5
			local grav = if p.gravity ~= nil then p.gravity else defaultGravity()

			wireEntries[i] = {
				id = item.handle.id,
				localId = p.localId,
				gen = item.handle.gen,
				offsetMs = WireCodec.clampI16Ms(offsetSec),
				lifeMs = math.max(1, WireCodec.clampU16Ms(lifeSec)),
				pos0QX = pqx,
				pos0QY = pqy,
				pos0QZ = pqz,
				vel0QX = vqx,
				vel0QY = vqy,
				vel0QZ = vqz,
				drag = if p.drag ~= nil and isFiniteNumber(p.drag) then p.drag else 0,
				gravX = grav.x,
				gravY = grav.y,
				gravZ = grav.z,
				flags = if p.flags ~= nil then p.flags else Types.FlagBits.VISIBLE,
			}
		end

		return {
			batchT0 = tBase,
			entries = wireEntries,
		}
	end

	self.applySpawnBatchWire = function(batch: Types.SpawnBatchWire): number
		if not isFiniteNumber(batch.batchT0) or math.abs(batch.batchT0) > MAX_ABS_TIMESTAMP then
			return 0
		end
		local applied = 0
		local entryCount = #batch.entries
		for i = 1, entryCount do
			local e = batch.entries[i]
			if not isFiniteNumber(e.drag) or not isFiniteVec3(e.gravX, e.gravY, e.gravZ) then
				continue
			end
			local posVec = FixedPoint.dequantizeVec3F64(e.pos0QX, e.pos0QY, e.pos0QZ)
			local velVec = FixedPoint.dequantizeVec3F64(e.vel0QX, e.vel0QY, e.vel0QZ)
			if not isFiniteVec3(posVec.x, posVec.y, posVec.z) or not isFiniteVec3(velVec.x, velVec.y, velVec.z) then
				continue
			end
			local tStart = batch.batchT0 + (e.offsetMs / 1000)
			if not isFiniteNumber(tStart) or math.abs(tStart) > MAX_ABS_TIMESTAMP then
				continue
			end
			local lifeSec = if e.lifeMs > 0 then math.clamp(e.lifeMs / 1000, 0.001, 60) else 5

			local created = self.spawn({
				position = posVec,
				velocity = velVec,
				drag = e.drag,
				gravity = vector.create(e.gravX, e.gravY, e.gravZ),
				lifetime = lifeSec,
				startTime = tStart,
				flags = e.flags,
				localId = e.localId,
			})
			if created ~= nil then
				applied += 1
			end
		end
		return applied
	end

	self.makeHitClaimWire = function(handle: Types.ProjectileHandle, hit: Types.HitCandidate): Types.HitClaimWire
		local pqx, pqy, pqz = FixedPoint.quantizeVec3I32(hit.position)
		local nqx, nqy, nqz = WireCodec.quantizeNormalI16(hit.normal)
		return {
			id = handle.id,
			gen = handle.gen,
			hitKind = hit.hitKind,
			targetId = hit.targetId,
			tClaim = hit.tHit,
			posQX = pqx,
			posQY = pqy,
			posQZ = pqz,
			normalQX = nqx,
			normalQY = nqy,
			normalQZ = nqz,
		}
	end

	self.confirmHitClaim = function(claim: Types.HitClaimWire, requestingPlayer: Player?): Types.HitConfirmWire?
		local function reject(reason: string): Types.HitConfirmWire?
			if DebugModule ~= nil then
				DebugModule.logHit(claim.id, tostring(claim.targetId), reason, tostring(claim.hitKind), "claim", true)
			end
			return nil
		end

		if claim.hitKind ~= "Hitbox" then
			return reject("not_hitbox_claim")
		end
		local tClaim = claim.tClaim
		if not isFiniteNumber(tClaim) or tClaim > scheduler.now then
			return reject("claim_time_invalid")
		end
		local pos = self.positionAt(claim, tClaim)
		if pos == nil then
			return reject("dead_or_stale_handle")
		end
		local off8 = claim.id * 8
		local off4 = claim.id * 4
		local tStart = buffer.readf64(entityStore.t0, off8)
		if tClaim < tStart or tClaim > buffer.readf64(entityStore.tEnd, off8) then
			return reject("claim_outside_lifetime")
		end
		if requestingPlayer ~= nil then
			local ownerId = handleOwnerUserId[packHandleKey(claim.id, claim.gen)]
			if ownerId == nil or ownerId ~= requestingPlayer.UserId then
				return reject("unauthorized_player_owner")
			end
		end
		if buffer.readu32(entityStore.lastHitTarget, off4) == claim.targetId then
			return reject("duplicate_target")
		end

		local gap, nx, ny, nz = hitHistory.gapAt(claim.targetId, tClaim, pos.x, pos.y, pos.z)
		if gap == nil then
			return reject("target_not_in_rewind_window")
		end

		local dragVal = buffer.readf32(entityStore.drag, off4)
		local elapsed = math.max(0, tClaim - tStart)
		local expDriftMargin = estimateExpDriftTolerance(dragVal, elapsed)
		local maxAllowedGap = scheduler.defaultProjRadius + rewindSlack + expDriftMargin
		if gap > maxAllowedGap then
			return reject("miss_after_rewind")
		end

		buffer.writeu32(entityStore.lastHitTarget, off4, claim.targetId)
		local pqx, pqy, pqz = FixedPoint.quantizeVec3I32(pos)
		local nqx, nqy, nqz = WireCodec.quantizeNormalI16(vector.create(nx, ny, nz))
		return {
			id = claim.id,
			gen = claim.gen,
			hitKind = claim.hitKind,
			targetId = claim.targetId,
			tHit = tClaim,
			posQX = pqx,
			posQY = pqy,
			posQZ = pqz,
			normalQX = nqx,
			normalQY = nqy,
			normalQZ = nqz,
		}
	end

	self.applyResyncWire = function(resync: Types.ResyncWire, requestingPlayer: Player?, localId: number?): boolean
		local function reject(reason: string): boolean
			if DebugModule ~= nil then
				DebugModule.logHit(resync.id, "none", reason, "none", "resync", true)
			end
			return false
		end

		if not entityStore.isAlive(resync.id, resync.gen) then
			return reject("dead_or_stale_handle")
		end

		local tNow = scheduler.now
		if not isFiniteNumber(tNow) or not isFiniteNumber(resync.tSync) then
			return reject("non_finite_timestamp")
		end
		if math.abs(resync.tSync) > MAX_ABS_TIMESTAMP then
			return reject("timestamp_out_of_bounds")
		end
		if math.abs(resync.tSync - tNow) > maxDesync then
			return reject("desync_window_exceeded")
		end

		local key = packHandleKey(resync.id, resync.gen)

		if requestingPlayer ~= nil then
			local ownerId = handleOwnerUserId[key]
			if ownerId == nil or ownerId ~= requestingPlayer.UserId then
				return reject("unauthorized_player_owner")
			end
		end

		local boundLocalId = handleToLocalId[key]
		if localId ~= nil then
			if boundLocalId == nil or boundLocalId ~= localId then
				return reject("local_id_mismatch")
			end
			local entityId = handleToEntityId[key]
			if entityId == nil or entityStore.localToServerId[localId] ~= entityId then
				return reject("local_id_unbound")
			end
		end

		local wallClock = os.clock()
		local prevResyncClock = lastResyncByKey[key]
		if prevResyncClock ~= nil and (wallClock - prevResyncClock) < minResyncInterval then
			return reject("resync_rate_limited")
		end
		lastResyncByKey[key] = wallClock

		local posVec = FixedPoint.dequantizeVec3F64(resync.posQX, resync.posQY, resync.posQZ)
		local velVec = FixedPoint.dequantizeVec3F64(resync.velQX, resync.velQY, resync.velQZ)
		if not isFiniteVec3(posVec.x, posVec.y, posVec.z) or not isFiniteVec3(velVec.x, velVec.y, velVec.z) then
			return reject("non_finite_state")
		end

		local off8 = resync.id * 8
		local off4 = resync.id * 4
		local oldT0 = buffer.readf64(entityStore.t0, off8)
		local oldEnd = buffer.readf64(entityStore.tEnd, off8)
		local elapsed = math.clamp(resync.tSync - oldT0, 0, maxDesync)

		local clientPos = ClosedFormLTI.evalPos(
			buffer.readf64(entityStore.pos0X, off8),
			buffer.readf64(entityStore.pos0Y, off8),
			buffer.readf64(entityStore.pos0Z, off8),
			buffer.readf64(entityStore.vel0X, off8),
			buffer.readf64(entityStore.vel0Y, off8),
			buffer.readf64(entityStore.vel0Z, off8),
			buffer.readf32(entityStore.gravX, off4),
			buffer.readf32(entityStore.gravY, off4),
			buffer.readf32(entityStore.gravZ, off4),
			buffer.readf32(entityStore.drag, off4),
			elapsed
		)
		if not isFiniteVec3(clientPos.x, clientPos.y, clientPos.z) then
			return reject("non_finite_server_eval")
		end

		local endTime = if isFiniteNumber(oldEnd) and oldEnd > resync.tSync
			then math.min(oldEnd, tNow + maxDesync + 60)
			else resync.tSync + 5

		local currentFlags = buffer.readu16(entityStore.flags, resync.id * 2)
		local safeFlags = if requestingPlayer ~= nil
			then bit32.bor(
				bit32.band(currentFlags, bit32.bnot(CLIENT_SAFE_FLAGS_MASK)),
				bit32.band(resync.flags, CLIENT_SAFE_FLAGS_MASK)
			)
			else resync.flags

		entityStore.writeState(
			resync.id,
			posVec.x,
			posVec.y,
			posVec.z,
			velVec.x,
			velVec.y,
			velVec.z,
			resync.tSync,
			endTime,
			buffer.readf32(entityStore.drag, off4),
			buffer.readf32(entityStore.gravX, off4),
			buffer.readf32(entityStore.gravY, off4),
			buffer.readf32(entityStore.gravZ, off4),
			safeFlags
		)

		if DebugModule ~= nil then
			local errMag = vector.magnitude(posVec - clientPos)
			DebugModule.logResync(resync.id, clientPos, posVec, isFiniteNumber(errMag) and errMag > 0.25)
		end
		return true
	end

	return self
end

print("BallisticCast V5.11.0 😎")
return BallisticCast