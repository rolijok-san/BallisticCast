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

    BallisticCast facade (v6).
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
	if type(x) ~= "number" then
		return false
	end
	return x == x and math.abs(x) < math.huge
end

local function isFiniteVec3(x: number, y: number, z: number): boolean
	return isFiniteNumber(x) and isFiniteNumber(y) and isFiniteNumber(z)
end

local function isValidInt(x: number?): boolean
	if type(x) ~= "number" then
		return false
	end
	return x == x and math.abs(x) < math.huge and math.floor(x) == x
end

local function isValidUint(x: number?): boolean
	if type(x) ~= "number" then
		return false
	end
	return x == x and x >= 0 and x < math.huge and math.floor(x) == x
end

local function isValidLocalId(id: number?): boolean
	return isValidUint(id) and (id :: number) <= Types.MAX_LOCAL_ID
end

local function isValidSlotId(id: number?, capacity: number): boolean
	if type(id) ~= "number" then
		return false
	end
	return id == id and id >= 0 and id < capacity and math.floor(id) == id
end

local MAX_RESYNC_DESYNC_SEC = 0.5
local MAX_ABS_TIMESTAMP = 1e9
local MAX_ABS_COORD = 2e6
local MAX_DRAG = 1e4
local MAX_LIFETIME_SEC = 65.535
local MIN_LIFETIME_SEC = 0.001
local MAX_SPAWN_BATCH_ENTRIES = 1024
local MAX_CAST_SIZE = Types.MAX_CAST_SIZE
local MAX_CLAIMS_PER_SEC = 60
local MAX_RESYNC_DRIFT_STUDS = 5
local MAX_RESYNC_VEL_DRIFT = 50
local MAX_RESYNC_TOTAL_DRIFT_STUDS = 20
local MAX_RESYNC_TOTAL_VEL_DRIFT = 200
local RESYNC_MIN_INTERVAL_SEC = 0.05
local REWIND_WINDOW_SEC = 0.25
local REWIND_SLACK = 0.5
local EXP_DRIFT_BASE_STUDS = 0.01
local EXP_DRIFT_MAX_STUDS = 0.1
local GEN_RADIX = 4294967296
local MAX_CAPACITY = 2097152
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

local function isValidDrag(d: number?): boolean
	if type(d) ~= "number" then
		return false
	end
	return d == d and d >= 0 and d <= MAX_DRAG
end

local function isValidFlags(f: number?): boolean
	return type(f) == "number" and isValidUint(f) and f <= 65535
end

local function estimateExpDriftTolerance(drag: number, elapsed: number): number
	if drag <= 1e-9 or elapsed <= 0 then
		return EXP_DRIFT_BASE_STUDS
	end
	local dampingFactor = math.min(math.abs(drag * elapsed), 60)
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
	codec: typeof(WireCodec),
	now: () -> number,
	activeCount: () -> number,
	capacity: () -> number,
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
	makeHitClaimWire: (handle: Types.ProjectileHandle, hit: Types.HitCandidate) -> Types.HitClaimWire?,
	confirmHitClaim: (claim: Types.HitClaimWire, requestingPlayer: Player?) -> Types.HitConfirmWire?,
	applyResyncWire: (resync: Types.ResyncWire, requestingPlayer: Player?, localId: number?) -> boolean,
	allocFailures: () -> number,
	entityStore: EntityStoreModule.EntityStore,
	hitboxGrid: HitboxGridModule.HitboxGrid,
	hitHistory: HitHistoryModule.HitHistory,
	worldGrid: WorldGridModule.WorldGrid,
	collision: SweptCollisionModule.SweptCollision,
	scheduler: StepperModule.Stepper,
	renderer: BulkRendererModule.BulkRenderer?,
}

local BallisticCast = {}

local function defaultGravity(): vector
	return vector.create(0, -workspace.Gravity, 0)
end

export type SpallConfig = {
	count: number,
	spread: number?,
	speedScale: number?,
	lifetime: number?,
	maxDepth: number?,
	capacityFraction: number?,
}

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
	maxClaimsPerSec: number?,
	maxResyncDriftStuds: number?,
	maxResyncVelDrift: number?,
	maxResyncTotalDriftStuds: number?,
	maxResyncTotalVelDrift: number?,
	spall: SpallConfig?,
}

function BallisticCast.new(config: BallisticCastConfig?): BallisticCastEngine
	local cfg: BallisticCastConfig = config or {}
	local cap = if cfg.capacity ~= nil and isFiniteNumber(cfg.capacity) and cfg.capacity > 0 then math.floor(cfg.capacity) else 10240
	assert(cap <= MAX_CAPACITY, "capacity exceeds 2097152")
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

	local maxClaims = if cfg.maxClaimsPerSec ~= nil and cfg.maxClaimsPerSec > 0 then cfg.maxClaimsPerSec else MAX_CLAIMS_PER_SEC
	local maxDrift = if cfg.maxResyncDriftStuds ~= nil and cfg.maxResyncDriftStuds >= 0 then cfg.maxResyncDriftStuds else MAX_RESYNC_DRIFT_STUDS
	local maxVelDrift = if cfg.maxResyncVelDrift ~= nil and cfg.maxResyncVelDrift >= 0 then cfg.maxResyncVelDrift else MAX_RESYNC_VEL_DRIFT
	local maxTotalDrift = if cfg.maxResyncTotalDriftStuds ~= nil and cfg.maxResyncTotalDriftStuds >= 0 then cfg.maxResyncTotalDriftStuds else MAX_RESYNC_TOTAL_DRIFT_STUDS
	local maxTotalVelDrift = if cfg.maxResyncTotalVelDrift ~= nil and cfg.maxResyncTotalVelDrift >= 0 then cfg.maxResyncTotalVelDrift else MAX_RESYNC_TOTAL_VEL_DRIFT
	local claimWindows: { [number]: { start: number, count: number } } = {}
	local resyncBaselines: { [number]: { writtenT0: number, t0: number, pos: { number }, vel: { number } } } = {}
	local warnedSerialFallback = false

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

	local nextId = 1
	local handleToEntityId: { [number]: number } = {}
	local handleToLocalId: { [number]: number } = {}
	local handleByLocalId: { [number]: Types.ProjectileHandle } = {}
	local handleOwnerUserId: { [number]: number } = {}
	local lastResyncByKey: { [number]: number } = {}
	local hitTargetsByHandle: { [number]: { [number]: boolean } } = {}
	local spallCfg = cfg.spall
	local spallCount = if spallCfg ~= nil and isFiniteNumber(spallCfg.count) and spallCfg.count >= 1 then math.floor(spallCfg.count) else 0
	local spallSpread = math.clamp(if spallCfg ~= nil and spallCfg.spread ~= nil then spallCfg.spread else 0.6, 0, 1.4)
	local spallSpeed = if spallCfg ~= nil and spallCfg.speedScale ~= nil then spallCfg.speedScale else 0.3
	local spallLife = if spallCfg ~= nil and spallCfg.lifetime ~= nil then spallCfg.lifetime else 1
	local spallMaxDepth = if spallCfg ~= nil and spallCfg.maxDepth ~= nil then spallCfg.maxDepth else 1
	local spallCapFrac = if spallCfg ~= nil and spallCfg.capacityFraction ~= nil then spallCfg.capacityFraction else 0.9
	local spallDepth: { [number]: number } = {}
	local spallHits: { [number]: number } = {}
	local spallQueue: { { params: SpawnParams, depth: number } } = {}
	local isStepping = false
	local deferredReleases: { { slot: number, gen: number, freeStore: boolean } } = {}
	local deferredDespawnKeys: { [number]: boolean } = {}

	local function packHandleKey(slot: number, gen: number): number
		return slot * GEN_RADIX + gen % GEN_RADIX
	end

	local function releaseHandleNow(slot: number, gen: number, freeStore: boolean): ()
		if not isValidSlotId(slot, cap) or not isValidUint(gen) then
			return
		end
		local key = packHandleKey(slot, gen)
		deferredDespawnKeys[key] = nil
		if freeStore then
			entityStore.free(slot, gen)
		end
		handleOwnerUserId[key] = nil
		lastResyncByKey[key] = nil
		resyncBaselines[key] = nil
		hitTargetsByHandle[key] = nil
		spallDepth[key] = nil
		spallHits[key] = nil
		local entityId = handleToEntityId[key]
		if entityId ~= nil then
			handleToEntityId[key] = nil
			entityStore.unbindServerSlot(entityId)
		end
		local localId = handleToLocalId[key]
		if localId ~= nil then
			handleToLocalId[key] = nil
			handleByLocalId[localId] = nil
			if entityId ~= nil and entityStore.localToServerId[localId] == entityId then
				entityStore.localToServerId[localId] = nil
			end
		end
		if renderer ~= nil then
			renderer.releasePart(BulkRendererModule.packKey(slot, gen))
		end
	end

	local function releaseHandle(slot: number, gen: number): ()
		if isStepping then
			deferredReleases[#deferredReleases + 1] = { slot = slot, gen = gen, freeStore = false }
			return
		end
		releaseHandleNow(slot, gen, false)
	end

	local function flushDeferredReleases(): ()
		for i = 1, #deferredReleases do
			local item = deferredReleases[i]
			releaseHandleNow(item.slot, item.gen, item.freeStore)
		end
		table.clear(deferredReleases)
		table.clear(deferredDespawnKeys)
	end

	local function queueSpall(slot: number, gen: number, hit: Types.HitCandidate): ()
		if not isValidSlotId(slot, cap) or not isValidUint(gen) then
			return
		end
		local parentFlags = buffer.readu16(entityStore.flags, slot * 2)
		if bit32.band(parentFlags, Types.FlagBits.SPALL) == 0 then
			return
		end
		local key = packHandleKey(slot, gen)
		local depth = spallDepth[key] or 0
		if depth >= spallMaxDepth then
			return
		end
		if entityStore.activeCount + #spallQueue + spallCount > cap * spallCapFrac then
			if DebugModule ~= nil then
				DebugModule.logHit(slot, "none", "spall_capacity_reached", "none", "spawn", true)
			end
			return
		end
		local hitIndex = (spallHits[key] or 0) + 1
		spallHits[key] = hitIndex

		local off8 = slot * 8
		local off4 = slot * 4
		local t0 = buffer.readf64(entityStore.t0, off8)
		local dragK = buffer.readf32(entityStore.drag, off4)
		local gx = buffer.readf32(entityStore.gravX, off4)
		local gy = buffer.readf32(entityStore.gravY, off4)
		local gz = buffer.readf32(entityStore.gravZ, off4)
		local rawHitT = if isFiniteNumber(hit.tHit) then hit.tHit else scheduler.now
		local spawnT0 = if isFiniteNumber(t0) then math.max(t0, rawHitT) else rawHitT
		local dtVel = if isFiniteNumber(t0) then math.max(0, spawnT0 - t0) else 0
		local vel = ClosedFormLTI.evalVel(
			buffer.readf64(entityStore.vel0X, off8),
			buffer.readf64(entityStore.vel0Y, off8),
			buffer.readf64(entityStore.vel0Z, off8),
			gx,
			gy,
			gz,
			dragK,
			dtVel
		)
		local baseSpeed = vector.magnitude(vel) * spallSpeed
		local rng = Random.new(bit32.bxor(slot * 73856093, (gen % 1048576) * 19349663, hitIndex * 83492791))
		local tanSpread = math.tan(spallSpread)
		local nLen = vector.magnitude(hit.normal)
		local safeNormal = if isFiniteNumber(nLen) and nLen > 1e-6 then (hit.normal / nLen) else vector.create(0, 1, 0)
		local origin = hit.position + safeNormal * scheduler.reentryEpsilon
		local gravity = vector.create(gx, gy, gz)

		for _ = 1, spallCount do
			local u = rng:NextUnitVector()
			local speedMul = 0.5 + 0.5 * rng:NextNumber()
			local raw = safeNormal + vector.create(u.X, u.Y, u.Z) * tanSpread
			if vector.magnitude(raw) > 1e-6 then
				spallQueue[#spallQueue + 1] = {
					params = {
						position = origin,
						velocity = vector.normalize(raw) * (baseSpeed * speedMul),
						drag = dragK,
						gravity = gravity,
						startTime = spawnT0,
						lifetime = spallLife,
						flags = parentFlags,
						castShape = entityStore.castShapes[slot],
						castSize = entityStore.castSizes[slot],
					},
					depth = depth + 1,
				}
			end
		end
	end

	local f32Scratch = buffer.create(4)
	local lastFullWarn = -math.huge

	local function roundF32(v: number): number
		buffer.writef32(f32Scratch, 0, v)
		return buffer.readf32(f32Scratch, 0)
	end

	local isProjectileAlive: (handle: Types.ProjectileHandle) -> boolean

	local function spawnProjectile(params: SpawnParams): Types.ProjectileHandle?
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

		local dragK = 0
		if params.drag ~= nil then
			if not isValidDrag(params.drag) then
				if DebugModule ~= nil then
					DebugModule.logHit(0, "none", "invalid_spawn_drag", "none", "spawn", true)
				end
				return nil
			end
			dragK = roundF32(params.drag)
		end
		local gx = roundF32(grav.x)
		local gy = roundF32(grav.y)
		local gz = roundF32(grav.z)

		local tStart = scheduler.now
		if params.startTime ~= nil then
			if not isFiniteNumber(params.startTime) or math.abs(params.startTime) > MAX_ABS_TIMESTAMP then
				if DebugModule ~= nil then
					DebugModule.logHit(0, "none", "invalid_spawn_scalars", "none", "spawn", true)
				end
				return nil
			end
			tStart = params.startTime
		end

		local life = 5
		if params.lifetime ~= nil then
			if not isFiniteNumber(params.lifetime) or params.lifetime <= 0 then
				if DebugModule ~= nil then
					DebugModule.logHit(0, "none", "invalid_spawn_scalars", "none", "spawn", true)
				end
				return nil
			end
			life = math.clamp(params.lifetime, MIN_LIFETIME_SEC, MAX_LIFETIME_SEC)
		end

		local tEnd = tStart + life
		if not isFiniteNumber(tStart) or not isFiniteNumber(tEnd) or math.abs(tStart) > MAX_ABS_TIMESTAMP or math.abs(tEnd) > MAX_ABS_TIMESTAMP then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "invalid_spawn_scalars", "none", "spawn", true)
			end
			return nil
		end

		local flagsVal = Types.FlagBits.VISIBLE
		if params.flags ~= nil then
			if not isValidFlags(params.flags) then
				if DebugModule ~= nil then
					DebugModule.logHit(0, "none", "invalid_spawn_flags", "none", "spawn", true)
				end
				return nil
			end
			flagsVal = params.flags
		end

		if params.localId ~= nil then
			if not isValidLocalId(params.localId) then
				if DebugModule ~= nil then
					DebugModule.logHit(0, "none", "invalid_spawn_local_id", "none", "spawn", true)
				end
				return nil
			end
		end

		if params.ownerUserId ~= nil then
			if not isValidInt(params.ownerUserId) then
				if DebugModule ~= nil then
					DebugModule.logHit(0, "none", "invalid_spawn_owner", "none", "spawn", true)
				end
				return nil
			end
		end

		local shape: any = params.castShape
		local size = params.castSize
		if (shape ~= nil and (Types.CastShapeId :: any)[shape] == nil)
			or (size ~= nil and not (isFiniteVec3(size.x, size.y, size.z) and math.min(size.x, size.y, size.z) > 0 and math.max(size.x, size.y, size.z) <= MAX_CAST_SIZE))
			or (shape == "Blockcast" and size == nil and cfg.defaultCastSize == nil)
		then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "invalid_spawn_cast", "none", "spawn", true)
			end
			return nil
		end

		local boundHandle = if params.localId ~= nil then handleByLocalId[params.localId] else nil
		if boundHandle ~= nil and isProjectileAlive(boundHandle) then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "duplicate_spawn_local_id", "none", "spawn", true)
			end
			return nil
		end

		local allocSlot, allocGen = entityStore.alloc()
		if allocSlot == nil or allocGen == nil then
			if DebugModule ~= nil then
				DebugModule.logHit(0, "none", "entity_store_full", "none", "spawn", true)
			end
			local clock = os.clock()
			if clock - lastFullWarn > 1 then
				lastFullWarn = clock
				warn(`BallisticCast: entity store full (capacity {cap}), {entityStore.allocFailures} spawns dropped`)
			end
			return nil
		end
		local slot: number = allocSlot
		local gen: number = allocGen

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
			gx,
			gy,
			gz,
			flagsVal,
			gen
		)

		local resolvedSize: vector = if size ~= nil
			then size
			else (cfg.defaultCastSize :: vector)
		entityStore.castShapes[slot] = shape
		entityStore.castSizes[slot] = resolvedSize

		local entityId = nextId
		nextId += 1
		local key = packHandleKey(slot, gen)
		handleToEntityId[key] = entityId
		entityStore.bindServerSlot(entityId, slot)
		if params.localId ~= nil then
			if boundHandle ~= nil then
				handleToLocalId[packHandleKey(boundHandle.id, boundHandle.gen)] = nil
			end
			handleByLocalId[params.localId] = { id = slot, gen = gen }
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

	local function flushSpall(): ()
		local maxSpallActive = math.floor(cap * spallCapFrac)
		for i = 1, #spallQueue do
			if entityStore.activeCount >= maxSpallActive then
				warn(`BallisticCast: spall capacity reached, {#spallQueue - i + 1} spall projectiles dropped`)
				break
			end
			local item = spallQueue[i]
			local handle = spawnProjectile(item.params)
			if handle ~= nil then
				spallDepth[packHandleKey(handle.id, handle.gen)] = item.depth
			end
		end
		table.clear(spallQueue)
	end

	isProjectileAlive = function(handle: Types.ProjectileHandle): boolean
		if type(handle) ~= "table" or not isValidSlotId(handle.id, cap) or not isValidUint(handle.gen) then
			return false
		end
		if isStepping and deferredDespawnKeys[packHandleKey(handle.id, handle.gen)] then
			return false
		end
		return entityStore.isAlive(handle.id, handle.gen)
	end

	local function despawnProjectile(handle: Types.ProjectileHandle): boolean
		if not isProjectileAlive(handle) then
			return false
		end
		if isStepping then
			if not entityStore.kill(handle.id, handle.gen) then
				return false
			end
			deferredDespawnKeys[packHandleKey(handle.id, handle.gen)] = true
			deferredReleases[#deferredReleases + 1] = { slot = handle.id, gen = handle.gen, freeStore = true }
			return true
		end
		if not entityStore.free(handle.id, handle.gen) then
			return false
		end
		releaseHandleNow(handle.id, handle.gen, false)
		return true
	end

	local function getPositionAt(handle: Types.ProjectileHandle, timestamp: number?): vector?
		if not isProjectileAlive(handle) then
			return nil
		end
		local tQuery = if timestamp ~= nil and isFiniteNumber(timestamp) then timestamp else scheduler.now
		local off8 = handle.id * 8
		local off4 = handle.id * 4
		local tStart = buffer.readf64(entityStore.t0, off8)
		local tEnd = buffer.readf64(entityStore.tEnd, off8)
		if not isFiniteNumber(tStart) or not isFiniteNumber(tEnd) or tEnd < tStart then
			if DebugModule ~= nil then
				DebugModule.logHit(handle.id, "none", "corrupt_lifetime_state", "none", "query", true)
			end
			return nil
		end
		local clampedT = math.clamp(tQuery, tStart, tEnd)
		local elapsed = math.max(0, clampedT - tStart)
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

	local function stepEngine(
		dt: number,
		onHit: ((handle: Types.ProjectileHandle, hit: Types.HitCandidate) -> ())?,
		onExpire: ((handle: Types.ProjectileHandle) -> ())?,
		raycastFn: ((origin: vector, direction: vector, radius: number, filter: { Instance }, castShape: SweptCollisionModule.CastShape?, castSize: vector?) -> RaycastResult?)?
	): number
		if isStepping then
			error("BallisticCast.step cannot be called re-entrantly", 2)
		end
		if not isFiniteNumber(dt) or dt < 0 then
			return 0
		end

		local function hitBridge(slot: number, gen: number, hit: Types.HitCandidate): ()
			if deferredDespawnKeys[packHandleKey(slot, gen)] then
				return
			end
			if spallCount > 0 then
				queueSpall(slot, gen, hit)
			end
			if DebugModule ~= nil then
				DebugModule.logHit(slot, tostring(hit.targetId), "candidate_selected", tostring(hit.hitKind), "step", false)
			end
			if onHit ~= nil then
				onHit({ id = slot, gen = gen }, hit)
			end
		end

		local function expireBridge(slot: number, gen: number): ()
			local despawned = deferredDespawnKeys[packHandleKey(slot, gen)] == true
			releaseHandle(slot, gen)
			if onExpire ~= nil and not despawned then
				onExpire({ id = slot, gen = gen })
			end
		end

		if not warnedSerialFallback and scheduler.pool ~= nil and raycastFn ~= nil then
			warnedSerialFallback = true
			warn("BallisticCast: raycastFn provided, Actor pool bypassed (serial stepping)")
		end

		isStepping = true
		local adaptedRaycast: SweptCollisionModule.RaycastHook? = if raycastFn ~= nil
			then function(origin: vector, direction: vector, filter: { Instance }, castShape: SweptCollisionModule.CastShape?, castSize: vector?, radius: number?): RaycastResult?
				return raycastFn(origin, direction, radius or scheduler.defaultProjRadius, filter, castShape, castSize)
			end
			else nil
		local ok, resultOrErr = xpcall(function(): number
			if scheduler.pool ~= nil and adaptedRaycast == nil then
				return scheduler.stepWithActors(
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
			end
			return scheduler.stepSerial(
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
		end, function(err: any): string
			return debug.traceback(tostring(err))
		end)
		isStepping = false
		flushDeferredReleases()
		if spallCount > 0 then
			flushSpall()
		end
		if not ok then
			error(`BallisticCast.step failed (partial step committed): {resultOrErr}`, 2)
		end
		return resultOrErr
	end

	local function renderEngine(timestamp: number?): number
		if renderer == nil then
			return 0
		end
		local tNow = if timestamp ~= nil and isFiniteNumber(timestamp) then timestamp else scheduler.now
		return renderer.syncFromEntityStore(entityStore, tNow)
	end

	local function buildSpawnBatchWire(
		entries: { { handle: Types.ProjectileHandle, params: SpawnParams } },
		batchT0: number?
	): Types.SpawnBatchWire
		local tBase = if batchT0 ~= nil and isFiniteNumber(batchT0) then batchT0 else scheduler.now
		local entryCount = math.min(#entries, MAX_SPAWN_BATCH_ENTRIES)
		if #entries > entryCount then
			warn(`BallisticCast: spawn batch truncated, {#entries - entryCount} entries dropped`)
		end
		local wireEntries: { Types.SpawnEntryWire } = {}
		local seenLocalIds: { [number]: boolean } = {}

		for i = 1, entryCount do
			local item = entries[i]
			if type(item) ~= "table" or not isProjectileAlive(item.handle) then
				continue
			end
			local p = item.params
			if type(p) ~= "table" then
				continue
			end
			local grav = if p.gravity ~= nil then p.gravity else defaultGravity()
			if not isValidKinematicsVec(p.position) or not isValidKinematicsVec(p.velocity) or not isValidKinematicsVec(grav) then
				continue
			end
			local dragVal = 0
			if p.drag ~= nil then
				if not isValidDrag(p.drag) then
					continue
				end
				dragVal = roundF32(p.drag)
			end
			local tItem = tBase
			if p.startTime ~= nil then
				if not isFiniteNumber(p.startTime) or math.abs(p.startTime) > MAX_ABS_TIMESTAMP then
					continue
				end
				tItem = p.startTime
			end
			local offsetSec = tItem - tBase
			local shape: Types.CastShape = entityStore.castShapes[item.handle.id] or scheduler.defaultCastShape
			local size: vector? = entityStore.castSizes[item.handle.id] or scheduler.defaultCastSize
			local radius = SweptCollisionModule.effectiveRadius(shape, scheduler.defaultProjRadius, size)
			if shape == "Raycast" or radius <= 0 then
				shape, size = "Raycast", nil
			elseif shape ~= "Blockcast" or size == nil then
				shape, size = "Spherecast", vector.one * (2 * radius)
			end
			if math.abs(offsetSec) > 32.767 then
				local debugSink = DebugModule
				if debugSink ~= nil then
					debugSink.logHit(item.handle.id, "none", "spawn_batch_offset_out_of_range", "none", "spawn", true)
				end
				continue
			end
			local lifeSec = 5
			if p.lifetime ~= nil then
				if not isFiniteNumber(p.lifetime) or p.lifetime <= 0 then
					continue
				end
				lifeSec = math.clamp(p.lifetime, MIN_LIFETIME_SEC, MAX_LIFETIME_SEC)
			end
			if p.localId ~= nil then
				if not isValidLocalId(p.localId) or seenLocalIds[p.localId] then
					continue
				end
				seenLocalIds[p.localId] = true
			end
			local pqx, pqy, pqz = FixedPoint.quantizeVec3I32(p.position)
			local vqx, vqy, vqz = FixedPoint.quantizeVec3I32(p.velocity)
			if pqx == nil or pqy == nil or pqz == nil or vqx == nil or vqy == nil or vqz == nil then
				continue
			end

			wireEntries[#wireEntries + 1] = {
				id = item.handle.id,
				localId = p.localId,
				gen = item.handle.gen,
				offsetMs = WireCodec.clampI16Ms(offsetSec),
				lifeMs = math.clamp(WireCodec.clampU16Ms(lifeSec), 1, 65535),
				pos0QX = pqx,
				pos0QY = pqy,
				pos0QZ = pqz,
				vel0QX = vqx,
				vel0QY = vqy,
				vel0QZ = vqz,
				drag = dragVal,
				gravX = roundF32(grav.x),
				gravY = roundF32(grav.y),
				gravZ = roundF32(grav.z),
				flags = if p.flags ~= nil and isValidFlags(p.flags) then p.flags else Types.FlagBits.VISIBLE,
				castShape = shape,
				castSize = size,
			}
		end

		return {
			version = Types.WIRE_VERSION,
			batchT0 = tBase,
			entries = wireEntries,
		}
	end

	local function applySpawnBatchWire(batch: Types.SpawnBatchWire): number
		if type(batch) == "table" and batch.decodeError ~= nil then
			return 0
		end
		if type(batch) == "table" and batch.version ~= Types.WIRE_VERSION then
			warn(`BallisticCast: spawn batch version {batch.version} rejected, expected {Types.WIRE_VERSION}`)
			return 0
		end
		if type(batch) ~= "table" or not isFiniteNumber(batch.batchT0) or math.abs(batch.batchT0) > MAX_ABS_TIMESTAMP then
			return 0
		end
		if type(batch.entries) ~= "table" then
			return 0
		end
		local applied = 0
		local entryCount = math.min(#batch.entries, MAX_SPAWN_BATCH_ENTRIES)
		if #batch.entries > entryCount then
			entityStore.allocFailures += #batch.entries - entryCount
			warn(`BallisticCast: spawn batch truncated, {#batch.entries - entryCount} entries dropped`)
		end
		local seenLocalIds: { [number]: boolean } = {}
		for i = 1, entryCount do
			local e = batch.entries[i]
			if type(e) ~= "table" or e.castShape == nil or (e.castShape ~= "Raycast" and e.castSize == nil) or not isValidDrag(e.drag) or not isFiniteVec3(e.gravX, e.gravY, e.gravZ) then
				continue
			end
			if e.localId ~= nil then
				if not isValidLocalId(e.localId) or seenLocalIds[e.localId] or entityStore.localToServerId[e.localId] ~= nil then
					continue
				end
				seenLocalIds[e.localId] = true
			end
			local posVec: vector? = FixedPoint.dequantizeVec3F64(e.pos0QX, e.pos0QY, e.pos0QZ)
			local velVec: vector? = FixedPoint.dequantizeVec3F64(e.vel0QX, e.vel0QY, e.vel0QZ)
			if posVec == nil or velVec == nil or not isValidKinematicsVec(posVec) or not isValidKinematicsVec(velVec) then
				continue
			end
			local tStart = batch.batchT0 + (e.offsetMs / 1000)
			if not isFiniteNumber(tStart) or math.abs(tStart) > MAX_ABS_TIMESTAMP then
				continue
			end
			local lifeSec = if isFiniteNumber(e.lifeMs) and e.lifeMs > 0
				then math.clamp(e.lifeMs / 1000, MIN_LIFETIME_SEC, MAX_LIFETIME_SEC)
				else MIN_LIFETIME_SEC
			local rawFlags = if e.flags ~= nil and isValidUint(e.flags) then e.flags else Types.FlagBits.VISIBLE
			local safeFlags = bit32.band(rawFlags, CLIENT_SAFE_FLAGS_MASK)
			if entityStore.activeCount >= cap then
				entityStore.allocFailures += 1
				continue
			end

			local created = spawnProjectile({
				position = posVec :: vector,
				velocity = velVec :: vector,
				drag = e.drag,
				gravity = vector.create(e.gravX, e.gravY, e.gravZ),
				lifetime = lifeSec,
				startTime = tStart,
				flags = safeFlags,
				castShape = e.castShape,
				castSize = e.castSize,
				localId = e.localId,
			})
			if created ~= nil then
				applied += 1
			end
		end
		return applied
	end

	local function makeHitClaimWire(handle: Types.ProjectileHandle, hit: Types.HitCandidate): Types.HitClaimWire?
		local pqx, pqy, pqz = FixedPoint.quantizeVec3I32(hit.position)
		if pqx == nil or pqy == nil or pqz == nil then
			return nil
		end
		local nqx, nqy, nqz = WireCodec.quantizeNormalI16(hit.normal)
		return {
			version = Types.WIRE_VERSION,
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

	local function confirmHitClaim(claim: Types.HitClaimWire, requestingPlayer: Player?): Types.HitConfirmWire?
		local function reject(reason: string): Types.HitConfirmWire?
			if DebugModule ~= nil then
				local logId = if type(claim) == "table" and isValidSlotId(claim.id, cap) then claim.id else 0
				local targetStr = if type(claim) == "table" then tostring(claim.targetId) else "none"
				local kindStr = if type(claim) == "table" then tostring(claim.hitKind) else "none"
				DebugModule.logHit(logId, targetStr, reason, kindStr, "claim", true)
			end
			return nil
		end

		if type(claim) == "table" and claim.decodeError ~= nil then
			return nil
		end
		if type(claim) == "table" and claim.version ~= Types.WIRE_VERSION then
			return reject("wire_version_mismatch")
		end
		if type(claim) ~= "table" or not isValidSlotId(claim.id, cap) or not isValidUint(claim.gen) then
			return reject("invalid_slot_id")
		end
		if not isValidUint(claim.targetId) then
			return reject("invalid_target_id")
		end
		if requestingPlayer ~= nil then
			local clock = os.clock()
			local window = claimWindows[requestingPlayer.UserId]
			if window == nil or clock - window.start >= 1 then
				for userId, other in claimWindows do
					if clock - other.start >= 1 then
						claimWindows[userId] = nil
					end
				end
				window = { start = clock, count = 0 }
				claimWindows[requestingPlayer.UserId] = window
			end
			if window.count >= maxClaims then
				return reject("claim_rate_limited")
			end
			window.count += 1
		end
		if claim.hitKind ~= "Hitbox" then
			return reject("not_hitbox_claim")
		end
		local tClaim = claim.tClaim
		if not isFiniteNumber(tClaim) or tClaim > scheduler.now + 1e-6 then
			return reject("claim_time_invalid")
		end
		local handle: Types.ProjectileHandle = { id = claim.id, gen = claim.gen }
		local pos = getPositionAt(handle, tClaim)
		if pos == nil then
			return reject("dead_or_stale_handle")
		end
		local off8 = claim.id * 8
		local off4 = claim.id * 4
		local tStart = buffer.readf64(entityStore.t0, off8)
		if tClaim < tStart or tClaim > buffer.readf64(entityStore.tEnd, off8) then
			return reject("claim_outside_lifetime")
		end
		local handleKey = packHandleKey(claim.id, claim.gen)
		if requestingPlayer ~= nil then
			local ownerId = handleOwnerUserId[handleKey]
			if ownerId == nil or ownerId ~= requestingPlayer.UserId then
				return reject("unauthorized_player_owner")
			end
		end

		local hitSet = hitTargetsByHandle[handleKey]
		if buffer.readu32(entityStore.lastHitTarget, off4) == claim.targetId or (hitSet ~= nil and hitSet[claim.targetId] == true) then
			return reject("duplicate_target")
		end

		local gap, nx, ny, nz = hitHistory.gapAt(claim.targetId, tClaim, pos.x, pos.y, pos.z)
		if gap == nil or nx == nil or ny == nil or nz == nil then
			return reject("target_not_in_rewind_window")
		end

		local dragVal = buffer.readf32(entityStore.drag, off4)
		local elapsed = math.max(0, tClaim - tStart)
		local expDriftMargin = estimateExpDriftTolerance(dragVal, elapsed)
		local projRadius = SweptCollisionModule.effectiveRadius(
			entityStore.castShapes[claim.id] or scheduler.defaultCastShape,
			scheduler.defaultProjRadius,
			entityStore.castSizes[claim.id] or scheduler.defaultCastSize
		)
		local maxAllowedGap = projRadius + rewindSlack + expDriftMargin
		if gap > maxAllowedGap then
			return reject("miss_after_rewind")
		end

		local pqx, pqy, pqz = FixedPoint.quantizeVec3I32(pos)
		if pqx == nil or pqy == nil or pqz == nil then
			return reject("position_not_representable")
		end
		if hitSet == nil then
			hitSet = {}
			hitTargetsByHandle[handleKey] = hitSet
		end
		hitSet[claim.targetId] = true
		buffer.writeu32(entityStore.lastHitTarget, off4, claim.targetId)
		local nqx, nqy, nqz = WireCodec.quantizeNormalI16(vector.create(nx, ny, nz))
		return {
			version = Types.WIRE_VERSION,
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

	local function applyResyncWire(resync: Types.ResyncWire, requestingPlayer: Player?, localId: number?): boolean
		local function reject(reason: string): boolean
			if DebugModule ~= nil then
				local logId = if type(resync) == "table" and isValidSlotId(resync.id, cap) then resync.id else 0
				DebugModule.logHit(logId, "none", reason, "none", "resync", true)
			end
			return false
		end

		if type(resync) == "table" and resync.decodeError ~= nil then
			return false
		end
		if type(resync) == "table" and resync.version ~= Types.WIRE_VERSION then
			return reject("wire_version_mismatch")
		end
		if type(resync) ~= "table" or not isValidSlotId(resync.id, cap) or not isValidUint(resync.gen) then
			return reject("invalid_slot_id")
		end
		local handle: Types.ProjectileHandle = { id = resync.id, gen = resync.gen }
		if not isProjectileAlive(handle) then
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

		if localId ~= nil then
			if not isValidLocalId(localId) then
				return reject("local_id_mismatch")
			end
			local boundLocalId = handleToLocalId[key]
			if boundLocalId == nil or boundLocalId ~= localId then
				return reject("local_id_mismatch")
			end
			local entityId = handleToEntityId[key]
			if entityId == nil or entityStore.localToServerId[localId] ~= entityId then
				return reject("local_id_unbound")
			end
		end

		local posVec: vector? = FixedPoint.dequantizeVec3F64(resync.posQX, resync.posQY, resync.posQZ)
		local velVec: vector? = FixedPoint.dequantizeVec3F64(resync.velQX, resync.velQY, resync.velQZ)
		if posVec == nil or velVec == nil or not isValidKinematicsVec(posVec) or not isValidKinematicsVec(velVec) then
			return reject("invalid_resync_kinematics")
		end

		local wallClock = os.clock()
		local prevResyncClock = lastResyncByKey[key]
		if prevResyncClock ~= nil and (wallClock - prevResyncClock) < minResyncInterval then
			return reject("resync_rate_limited")
		end

		local off8 = resync.id * 8
		local off4 = resync.id * 4
		local oldT0 = buffer.readf64(entityStore.t0, off8)
		local oldEnd = buffer.readf64(entityStore.tEnd, off8)
		local elapsed = math.max(0, resync.tSync - oldT0)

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

		if not isFiniteNumber(oldEnd) or oldEnd <= resync.tSync then
			return reject("resync_after_expiry")
		end
		local endTime = math.min(oldEnd, tNow + maxDesync + 60)

		if requestingPlayer ~= nil then
			local base = resyncBaselines[key]
			if base == nil or base.writtenT0 ~= oldT0 then
				base = {
					writtenT0 = oldT0,
					t0 = oldT0,
					pos = { buffer.readf64(entityStore.pos0X, off8), buffer.readf64(entityStore.pos0Y, off8), buffer.readf64(entityStore.pos0Z, off8) },
					vel = { buffer.readf64(entityStore.vel0X, off8), buffer.readf64(entityStore.vel0Y, off8), buffer.readf64(entityStore.vel0Z, off8) },
				}
				resyncBaselines[key] = base
			end
			local dt = resync.tSync - base.t0
			if dt < 0 then
				return reject("resync_before_baseline")
			end
			local gx = buffer.readf32(entityStore.gravX, off4)
			local gy = buffer.readf32(entityStore.gravY, off4)
			local gz = buffer.readf32(entityStore.gravZ, off4)
			local k = buffer.readf32(entityStore.drag, off4)
			local p, v = base.pos, base.vel
			local expectedPos = ClosedFormLTI.evalPos(p[1], p[2], p[3], v[1], v[2], v[3], gx, gy, gz, k, dt)
			local expectedVel = ClosedFormLTI.evalVel(v[1], v[2], v[3], gx, gy, gz, k, dt)
			local currentVel = ClosedFormLTI.evalVel(
				buffer.readf64(entityStore.vel0X, off8),
				buffer.readf64(entityStore.vel0Y, off8),
				buffer.readf64(entityStore.vel0Z, off8),
				gx, gy, gz, k, elapsed
			)
			if not (vector.magnitude(posVec :: vector - clientPos) <= maxDrift and vector.magnitude(velVec :: vector - currentVel) <= maxVelDrift) then
				return reject("resync_drift_exceeded")
			end
			if not (vector.magnitude(posVec :: vector - expectedPos) <= maxTotalDrift and vector.magnitude(velVec :: vector - expectedVel) <= maxTotalVelDrift) then
				return reject("resync_total_drift_exceeded")
			end
			base.writtenT0 = resync.tSync
		else
			resyncBaselines[key] = nil
		end

		local currentFlags = buffer.readu16(entityStore.flags, resync.id * 2)
		local incomingFlags = if isValidUint(resync.flags) then resync.flags else currentFlags
		local safeFlags = bit32.bor(
			bit32.band(currentFlags, bit32.bnot(CLIENT_SAFE_FLAGS_MASK)),
			bit32.band(incomingFlags, CLIENT_SAFE_FLAGS_MASK)
		)

		lastResyncByKey[key] = wallClock
		entityStore.writeState(
			resync.id,
			(posVec :: vector).x,
			(posVec :: vector).y,
			(posVec :: vector).z,
			(velVec :: vector).x,
			(velVec :: vector).y,
			(velVec :: vector).z,
			resync.tSync,
			endTime,
			buffer.readf32(entityStore.drag, off4),
			buffer.readf32(entityStore.gravX, off4),
			buffer.readf32(entityStore.gravY, off4),
			buffer.readf32(entityStore.gravZ, off4),
			safeFlags,
			resync.gen
		)

		if DebugModule ~= nil then
			local errMag = vector.magnitude((posVec :: vector) - clientPos)
			DebugModule.logResync(resync.id, clientPos, posVec :: vector, isFiniteNumber(errMag) and errMag > 0.25)
		end
		return true
	end

	local function getNow(): number
		return scheduler.now
	end

	local function getActiveCount(): number
		return entityStore.activeCount
	end

	local function getCapacity(): number
		return cap
	end

	return {
		codec = WireCodec,
		now = getNow,
		activeCount = getActiveCount,
		capacity = getCapacity,
		spawn = spawnProjectile,
		despawn = despawnProjectile,
		isAlive = isProjectileAlive,
		positionAt = getPositionAt,
		step = stepEngine,
		render = renderEngine,
		buildSpawnBatchWire = buildSpawnBatchWire,
		applySpawnBatchWire = applySpawnBatchWire,
		makeHitClaimWire = makeHitClaimWire,
		confirmHitClaim = confirmHitClaim,
		applyResyncWire = applyResyncWire,
		allocFailures = function(): number
			return entityStore.allocFailures
		end,
		entityStore = entityStore,
		hitboxGrid = hitboxGrid,
		hitHistory = hitHistory,
		worldGrid = worldGrid,
		collision = collision,
		scheduler = scheduler,
		renderer = renderer,
	}
end

return BallisticCast