--!strict
--!native
--[[
 crimoFD 2026 
oooooooooo.        .o.       ooooo        ooooo        ooooo  .oooooo..o ooooooooooooo ooooo   .oooooo.     .oooooo.         .o.        .oooooo..o ooooooooooooo 
`888'   `Y8b      .888.      `888'        `888'        `888' d8P'    `Y8 8'   888   `8 `888'  d8P'  `Y8b   d8P'  `Y8b       .888.      d8P'    `Y8 8'   888   `8 
 888     888     .8"888.      888          888          888  Y88bo.           888       888  888          888              .8"888.     Y88bo.           888      
 888oooo888'    .8' `888.     888          888          888   `"Y8888o.       888       888  888          888             .8' `888.     `"Y8888o.       888      
 888    `88b   .88ooo8888.    888          888          888       `"Y8b      888       888  888          888            .88ooo8888.        `"Y8b      888      
 888    .88P  .8'     `888.   888       o  888       o  888  oo     .d8P      888       888  `88b    ooo  `88b    ooo   .8'     `888.  oo     .d8P      888      
o888bood8P'  o88o     o8888o o888ooooood8 o888ooooood8 o888o 8""88888P'      o888o     o888o  `Y8bood8P'   `Y8bood8P'  o88o     o8888o 8""88888P'      o888o     

    BallisticController (V5)

    Runtime integration layer binding the simulation engine to the Roblox
    frame loop, spatial acceleration structures, network codecs, and server
    hit validation.

    The controller drives advancement on RunService.Heartbeat (or RenderStepped
    on the client when requested) and updates HitboxGrid and WorldGrid from
    scene geometry. Static world parts are projected onto world-aligned
    bounding boxes via h = 0.5 * |R| * s so occupancy queries remain axis-aligned
    regardless of part orientation.

    The client simulation is a prediction and the server is the authority; no
    cross-machine bit-exactness is assumed, since float exp() for drag may differ
    in the last bits between CPUs. Initial spawn states are snapped onto a
    1/1024-stud fixed-point lattice (maximum rounding error 2^-11 per axis) to
    bound wire size, and drag coefficients are clamped to k >= 0 prior to writing
    EntityStore buffers or serializing SpawnBatch packets through WireCodec.
    Hit claims are confirmed by the server within tolerance and resynced on
    divergence. On the server, raw candidate impacts pass through an optional
    validation predicate before dispatching gameplay side effects.

    Call setEngine(engine) prior to starting the loop, loading static world
    geometry, or spawning projectiles, and call destroy() on teardown to
    release the RunService connection.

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

local RunService = game:GetService("RunService")

local Types = require(script.Parent.Types)
local Presets = require(script.Parent.Presets)
local WireCodec = require(script.Parent.Net.WireCodec)
local EntityStoreModule = require(script.Parent.Core.EntityStore)
local HitboxGridModule = require(script.Parent.Core.HitboxGrid)
local HitHistoryModule = require(script.Parent.Core.HitHistory)
local WorldGridModule = require(script.Parent.Core.WorldGrid)
local SweptCollisionModule = require(script.Parent.Pipeline.SweptCollision)
local StepperModule = require(script.Parent.Pipeline.Stepper)
local BulkRendererModule = require(script.Parent.Render.BulkRenderer)

export type HitValidator = (slot: number, gen: number, hit: Types.HitCandidate, now: number) -> boolean
export type HitActionHandler = (slot: number, gen: number, hit: Types.HitCandidate) -> ()
export type ExpireActionHandler = (slot: number, gen: number) -> ()
export type ActorDispatchHandler = (actor: Actor, payload: StepperModule.WorkerBatchPayload) -> boolean

export type ControllerConfig = {
	preset: Presets.PresetConfig?,
	overrides: Presets.OverrideConfig?,
	isServer: boolean?,
	useRenderSteppedOnClient: boolean?,
	validateHit: HitValidator?,
	onValidatedHit: HitActionHandler?,
	onRejectedHit: HitActionHandler?,
	onExpire: ExpireActionHandler?,
	onTerminate: ExpireActionHandler?,
}

export type EngineBinding = {
	entityStore: EntityStoreModule.EntityStore,
	hitboxGrid: HitboxGridModule.HitboxGrid,
	hitHistory: HitHistoryModule.HitHistory?,
	worldGrid: WorldGridModule.WorldGrid,
	collision: SweptCollisionModule.SweptCollision,
	scheduler: StepperModule.Stepper,
	renderer: BulkRendererModule.BulkRenderer?,
}

export type BallisticController = { 
	isServer: boolean,
	running: boolean,
	config: Presets.PresetConfig,
	setEngine: (engine: EngineBinding?) -> (),
	registerActor: (actor: Actor) -> (),
	clearActors: () -> (),
	setDispatchHandler: (handler: ActorDispatchHandler?) -> (),
	start: () -> (),
	stop: () -> (),
	stepOnce: (dt: number) -> number,
	loadStaticWorld: (instances: { Instance }, cellSize: number?) -> number,
	updateStaticInstance: (inst: Instance, occupied: boolean) -> (),
	rebuildStaticWorld: (cellSize: number?) -> number,
	syncHitboxes: (records: { Types.HitboxRecord }, dt: number?) -> number,
	encodeSpawns: (batchT0: number, entries: { Types.SpawnEntryWire }) -> buffer,
	decodeSpawns: (payload: buffer) -> Types.SpawnBatchWire,
	encodeClaim: (claim: Types.HitClaimWire) -> buffer,
	decodeClaim: (payload: buffer) -> Types.HitClaimWire,
	encodeConfirm: (confirm: Types.HitConfirmWire) -> buffer,
	decodeConfirm: (payload: buffer) -> Types.HitConfirmWire,
	encodeResync: (resync: Types.ResyncWire) -> buffer,
	decodeResync: (payload: buffer) -> Types.ResyncWire,
	destroy: () -> (),
}

local function computeHalfExtents(cf: CFrame, size: Vector3): (number, number, number)
	local hx = 0.5 * (math.abs(cf.XVector.X) * size.X + math.abs(cf.YVector.X) * size.Y + math.abs(cf.ZVector.X) * size.Z)
	local hy = 0.5 * (math.abs(cf.XVector.Y) * size.X + math.abs(cf.YVector.Y) * size.Y + math.abs(cf.ZVector.Y) * size.Z)
	local hz = 0.5 * (math.abs(cf.XVector.Z) * size.X + math.abs(cf.YVector.Z) * size.Y + math.abs(cf.ZVector.Z) * size.Z)
	return hx, hy, hz
end

local BallisticControllerModule = {}

function BallisticControllerModule.new(cfgInput: ControllerConfig?): BallisticController
	local cfg: ControllerConfig = cfgInput or ({} :: ControllerConfig)
	local basePreset: Presets.PresetConfig = if cfg.preset ~= nil
		then cfg.preset
		elseif RunService:IsServer() then Presets.ServerAuthoritative
		else Presets.Balanced
	local resolvedConfig: Presets.PresetConfig = Presets.merge(basePreset, cfg.overrides)
	local serverMode: boolean = if cfg.isServer ~= nil then cfg.isServer else RunService:IsServer()
	local useRenderStepped: boolean = if cfg.useRenderSteppedOnClient ~= nil then cfg.useRenderSteppedOnClient else false

	local engineRef: EngineBinding? = nil
	local stepConn: RBXScriptConnection? = nil
	local runningFlag = false
	local trackedStaticParts: { BasePart } = {}
	local trackedIndexByPart: { [BasePart]: number } = {}
	local pendingActors: { Actor } = {}
	local pendingDispatchHandler: ActorDispatchHandler? = nil
	local prevCenterById: { [number]: vector } = {}
	local prevAxisEndById: { [number]: vector } = {}
	local nextCenterById: { [number]: vector } = {}
	local nextAxisEndById: { [number]: vector } = {}

	local validateHitFn: HitValidator? = cfg.validateHit
	local onValidatedHitFn: HitActionHandler? = cfg.onValidatedHit
	local onRejectedHitFn: HitActionHandler? = cfg.onRejectedHit
	local onExpireFn: ExpireActionHandler? = cfg.onExpire
	local onTerminateFn: ExpireActionHandler? = cfg.onTerminate

	local function handleRawHit(slot: number, gen: number, hit: Types.HitCandidate): ()
		local eng = engineRef
		local nowClock = if eng ~= nil then eng.scheduler.now else os.clock()
		local validator = validateHitFn
		if serverMode and validator ~= nil then
			if not validator(slot, gen, hit, nowClock) then
				local rejected = onRejectedHitFn
				if rejected ~= nil then
					rejected(slot, gen, hit)
				end
				return
			end
		end
		local validated = onValidatedHitFn
		if validated ~= nil then
			validated(slot, gen, hit)
		end
	end

	local function handleRawExpire(slot: number, gen: number): ()
		local expiredCb = onExpireFn
		if expiredCb ~= nil then
			expiredCb(slot, gen)
		end
	end

	local function handleRawTerminate(slot: number, gen: number): ()
		local termCb = onTerminateFn
		if termCb ~= nil then
			termCb(slot, gen)
		end
	end

	local function syncSchedulerActors(eng: EngineBinding): ()
		for i = 1, #pendingActors do
			eng.scheduler.registerActor(pendingActors[i])
		end
		if pendingDispatchHandler ~= nil then
			eng.scheduler.setDispatchHandler(pendingDispatchHandler)
		end
	end

	local function setEngine(engine: EngineBinding?): ()
		engineRef = engine
		if engine ~= nil then
			syncSchedulerActors(engine)
		end
	end

	local function registerActor(actor: Actor): ()
		local exists = false
		for i = 1, #pendingActors do
			if pendingActors[i] == actor then
				exists = true
				break
			end
		end
		if not exists then
			table.insert(pendingActors, actor)
		end
		local eng = engineRef
		if eng ~= nil then
			eng.scheduler.registerActor(actor)
		end
	end

	local function clearActors(): ()
		table.clear(pendingActors)
		local eng = engineRef
		if eng ~= nil then
			eng.scheduler.clearActors()
		end
	end

	local function setDispatchHandler(handler: ActorDispatchHandler?): ()
		pendingDispatchHandler = handler
		local eng = engineRef
		if eng ~= nil then
			eng.scheduler.setDispatchHandler(handler)
		end
	end

	local function stepOnce(dt: number): number
		local safeDt = if dt > 0 then dt else 0
		local eng = engineRef
		if safeDt <= 0 or eng == nil then
			return 0
		end

		local scheduler = eng.scheduler
		local processed = 0
		if scheduler.useActors and #scheduler.actors > 0 then
			processed = scheduler.stepWithActors(
				eng.entityStore,
				eng.hitboxGrid,
				eng.worldGrid,
				eng.collision,
				safeDt,
				handleRawHit,
				handleRawExpire,
				nil,
				handleRawTerminate,
				scheduler.actorChunkSize
			)
		else
			processed = scheduler.stepSerial(
				eng.entityStore,
				eng.hitboxGrid,
				eng.worldGrid,
				eng.collision,
				safeDt,
				handleRawHit,
				handleRawExpire,
				nil,
				handleRawTerminate
			)
		end

		if resolvedConfig.enableRenderer and eng.renderer ~= nil then
			eng.renderer.syncFromEntityStore(eng.entityStore, scheduler.now)
		end

		return processed
	end

	local controller: BallisticController

	local function stop(): ()
		runningFlag = false
		if controller ~= nil then
			controller.running = false
		end
		if stepConn ~= nil then
			stepConn:Disconnect()
			stepConn = nil
		end
	end

	local function start(): ()
		if runningFlag then
			return
		end
		runningFlag = true
		if controller ~= nil then
			controller.running = true
		end

		local signal: RBXScriptSignal = if not serverMode and useRenderStepped
			then RunService.RenderStepped
			else RunService.Heartbeat

		stepConn = signal:Connect(function(dt: number)
			stepOnce(dt)
		end)
	end

	local function markPartBounds(eng: EngineBinding, part: BasePart, _stepSize: number): ()
		local cf = part.CFrame
		local pos = cf.Position
		local hx, hy, hz = computeHalfExtents(cf, part.Size)
		eng.worldGrid.markStaticBounds(
			vector.create(pos.X - hx, pos.Y - hy, pos.Z - hz),
			vector.create(pos.X + hx, pos.Y + hy, pos.Z + hz)
		)
	end

	local function trackPart(part: BasePart): ()
		if trackedIndexByPart[part] ~= nil then
			return
		end
		local nextIdx = #trackedStaticParts + 1
		trackedStaticParts[nextIdx] = part
		trackedIndexByPart[part] = nextIdx
	end

	local function untrackPart(part: BasePart): ()
		local idx = trackedIndexByPart[part]
		if idx == nil then
			return
		end
		local lastIdx = #trackedStaticParts
		local lastPart: BasePart? = trackedStaticParts[lastIdx]
		trackedStaticParts[idx] = lastPart :: any
		trackedStaticParts[lastIdx] = nil :: any
		if lastPart then
			trackedIndexByPart[lastPart :: BasePart] = idx
		end
		trackedIndexByPart[part] = nil
	end

	local function rebuildStaticWorld(cellSize: number?): number
		local eng = engineRef
		if eng == nil then
			return 0
		end
		eng.worldGrid.clearStatic()
		local stepSize = if cellSize ~= nil and cellSize > 0 then cellSize else resolvedConfig.worldCellSize
		local marked = 0

		for i = 1, #trackedStaticParts do
			local part = trackedStaticParts[i]
			if part.Parent ~= nil and part.CanCollide then
				markPartBounds(eng, part, stepSize)
				marked += 1
			end
		end

		return marked
	end

	local function loadStaticWorld(instances: { Instance }, cellSize: number?): number
		local eng = engineRef
		if eng == nil then
			return 0
		end
		local stepSize = if cellSize ~= nil and cellSize > 0 then cellSize else resolvedConfig.worldCellSize
		local marked = 0

		for i = 1, #instances do
			local inst = instances[i]
			if inst:IsA("BasePart") and inst.CanCollide then
				trackPart(inst)
				markPartBounds(eng, inst, stepSize)
				marked += 1
			end
		end

		return marked
	end

	local rebuildQueued = false

	local function updateStaticInstance(inst: Instance, occupied: boolean): ()
		local eng = engineRef
		if eng == nil or not inst:IsA("BasePart") then
			return
		end
		local cellSz = resolvedConfig.worldCellSize

		if occupied then
			trackPart(inst)
			markPartBounds(eng, inst, cellSz)
		else
			untrackPart(inst)
			if not rebuildQueued then
				rebuildQueued = true
				task.defer(function()
					rebuildQueued = false
					rebuildStaticWorld(cellSz)
				end)
			end
		end
	end

	local function syncHitboxes(records: { Types.HitboxRecord }, dt: number?): number
		local eng = engineRef
		if eng == nil then
			return 0
		end
		local stepDt = if dt ~= nil and dt > 0 then dt else 0
		eng.hitboxGrid.clear()
		local count = #records
		for i = 1, count do
			local rec = records[i]
			local id = rec.id
			local center = rec.center
			local prevCenter: vector? = prevCenterById[id]
			local prevAxisEnd: vector? = prevAxisEndById[id]

			local hasExplicitVel = rec.velocity.x ~= 0 or rec.velocity.y ~= 0 or rec.velocity.z ~= 0
			if not hasExplicitVel and prevCenter and stepDt > 0 then
				rec.velocity = (center - (prevCenter :: vector)) / stepDt
			elseif not hasExplicitVel and (not prevCenter or stepDt <= 0) then
				rec.velocity = vector.zero
			end

			if rec.kind == "Capsule" and not hasExplicitVel and prevCenter and prevAxisEnd then
				rec.axisEnd = (prevAxisEnd :: vector) + (center - (prevCenter :: vector))
			end

			nextCenterById[id] = center
			nextAxisEndById[id] = rec.axisEnd
			eng.hitboxGrid.upsert(rec)
		end
		prevCenterById, nextCenterById = nextCenterById, prevCenterById
		prevAxisEndById, nextAxisEndById = nextAxisEndById, prevAxisEndById
		table.clear(nextCenterById)
		table.clear(nextAxisEndById)
		local history = eng.hitHistory
		if serverMode and history ~= nil then
			history.record(eng.scheduler.now, records)
		end
		return count
	end

	local function encodeSpawns(batchT0: number, entries: { Types.SpawnEntryWire }): buffer
		return WireCodec.encodeSpawnBatch({
			version = Types.WIRE_VERSION,
			batchT0 = batchT0,
			entries = entries,
		})
	end

	local function decodeSpawns(payload: buffer): Types.SpawnBatchWire
		return WireCodec.decodeSpawnBatch(payload)
	end

	local function encodeClaim(claim: Types.HitClaimWire): buffer
		return WireCodec.encodeHitClaim(claim)
	end

	local function decodeClaim(payload: buffer): Types.HitClaimWire
		return WireCodec.decodeHitClaim(payload)
	end

	local function encodeConfirm(confirm: Types.HitConfirmWire): buffer
		return WireCodec.encodeHitConfirm(confirm)
	end

	local function decodeConfirm(payload: buffer): Types.HitConfirmWire
		return WireCodec.decodeHitConfirm(payload)
	end

	local function encodeResync(resync: Types.ResyncWire): buffer
		return WireCodec.encodeResync(resync)
	end

	local function decodeResync(payload: buffer): Types.ResyncWire
		return WireCodec.decodeResync(payload)
	end

	local function destroy(): ()
		stop()
		table.clear(trackedStaticParts)
		table.clear(trackedIndexByPart)
		table.clear(pendingActors)
		table.clear(prevCenterById)
		table.clear(prevAxisEndById)
		pendingDispatchHandler = nil
		engineRef = nil
	end

	controller = {
		isServer = serverMode,
		running = runningFlag,
		config = resolvedConfig,
		setEngine = setEngine,
		registerActor = registerActor,
		clearActors = clearActors,
		setDispatchHandler = setDispatchHandler,
		start = start,
		stop = stop,
		stepOnce = stepOnce,
		loadStaticWorld = loadStaticWorld,
		updateStaticInstance = updateStaticInstance,
		rebuildStaticWorld = rebuildStaticWorld,
		syncHitboxes = syncHitboxes,
		encodeSpawns = encodeSpawns,
		decodeSpawns = decodeSpawns,
		encodeClaim = encodeClaim,
		decodeClaim = decodeClaim,
		encodeConfirm = encodeConfirm,
		decodeConfirm = decodeConfirm,
		encodeResync = encodeResync,
		decodeResync = decodeResync,
		destroy = destroy,
	}

	return controller
end

return BallisticControllerModule