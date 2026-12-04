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

    Frame step scheduler, f64 time clock, Actor worker dispatch, and swept-collision runner

    Time-of-impact handoff: one span is covered by totalSplits substeps fixed when the span opens (and reopened after a
    ricochet rebase). A hit chain that fills the per-substep hop budget resumes from the first unresolved instant
    instead of dropping the remainder, up to MAX_SPAN_HOPS hops per span; serial, Actor and fallback paths share this loop.
    Closed ricochet orbits (corner traps) are resolved by cycle detection: when a rebase reproduces a recent base
    position and velocity, the orbit is periodic and the projectile is settled deterministically at rest (zero velocity at
    the last rebase point) instead of looping. MAX_SPAN_HOPS remains as a final safety net for non-recurring orbits; a span
    still unresolved after that many hops frees the projectile through the expiry path on all three paths.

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
local CurvatureBound = require(script.Parent.Parent.Math.CurvatureBound)
local EntityStoreModule = require(script.Parent.Parent.Core.EntityStore)
local HitboxGridModule = require(script.Parent.Parent.Core.HitboxGrid)
local WorldGridModule = require(script.Parent.Parent.Core.WorldGrid)
local SweptCollisionModule = require(script.Parent.Parent.Pipeline.SweptCollision)

type DebugSink = {
	getVerbosity: () -> string,
	drawTrajectory: (simPrev: vector, simCurr: vector, anaPrev: vector, anaCurr: vector) -> (),
	logHit: (id: number, winner: string, reason: string, hitKind: string, phase: string, isError: boolean) -> (),
}

local function resolveDebug(): DebugSink?
	local root = script.Parent and script.Parent.Parent
	local mod = if root ~= nil then root:FindFirstChild("Debug") else nil
	if mod ~= nil and mod:IsA("ModuleScript") then
		return require(mod) :: DebugSink
	end
	return nil
end

local DebugModule: DebugSink? = nil

local function getDebug(): DebugSink?
	if DebugModule == nil then
		DebugModule = resolveDebug()
	end
	return DebugModule
end

export type SlotStepOutput = {
	slot: number,
	gen: number,
	endX: number,
	endY: number,
	endZ: number,
	expired: boolean,
	settled: boolean,
	terminated: boolean?,
	hits: { Types.HitCandidate },
	pierceUsed: number,
	ricochetUsed: number,
	rebased: boolean?,
	baseX: number?,
	baseY: number?,
	baseZ: number?,
	velX: number?,
	velY: number?,
	velZ: number?,
	tBase: number?,
}

export type SerializedStaticBox = {
	minX: number,
	minY: number,
	minZ: number,
	maxX: number,
	maxY: number,
	maxZ: number,
}

export type WorkerBatchJob = {
	batchId: number,
	tickId: number,
	dt: number,
	now: number,
	pierceCap: number,
	ricochetCap: number,
	reentryEpsilon: number,
	slots: { number },
	gens: { number },
	startXs: { number },
	startYs: { number },
	startZs: { number },
	endXs: { number },
	endYs: { number },
	endZs: { number },
	tStarts: { number },
	tEnds: { number },
	flagsList: { number },
	projRadii: { number },
	castShapes: { SweptCollisionModule.CastShape }?,
	castSizes: { vector? }?,
	ignoreTargets: { number },
	hasDynamicList: { boolean },
	baseXs: { number }?,
	baseYs: { number }?,
	baseZs: { number }?,
	velXs: { number }?,
	velYs: { number }?,
	velZs: { number }?,
	drags: { number }?,
	gravXs: { number }?,
	gravYs: { number }?,
	gravZs: { number }?,
	tBases: { number }?,
	hitboxCellSize: number?,
	worldCellSize: number?,
	hitboxRecords: { Types.HitboxRecord }?,
	staticBoxes: { SerializedStaticBox }?,
}

export type WorkerBatchPayload = {
	job: WorkerBatchJob,
	maxChordLength: number,
	sagittaEpsilon: number,
	maxSplits: number,
	raycastFilter: { Instance }?,
}

export type ParallelPoolHandle = {
	busy: boolean,
	carryDt: number,
	shouldRun: (count: number) -> boolean,
	destroy: () -> (),
	run: (
		stepper: Stepper,
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		stepDt: number,
		onHit: ((slot: number, gen: number, hit: Types.HitCandidate) -> ())?,
		onExpire: ((slot: number, gen: number) -> ())?,
		onTerminate: ((slot: number, gen: number) -> ())?
	) -> number,
}

export type Stepper = {
	now: number,
	tickId: number,
	useActors: boolean,
	actors: { Actor },
	pool: ParallelPoolHandle?,
	actorChunkSize: number,
	maxChordLength: number,
	sagittaEpsilon: number,
	maxSplits: number,
	pierceCap: number,
	ricochetCap: number,
	reentryEpsilon: number,
	defaultProjRadius: number,
	defaultCastShape: SweptCollisionModule.CastShape,
	defaultCastSize: vector?,
	setClock: (timestamp: number) -> (),
	advanceClock: (dt: number) -> number,
	registerActor: (actor: Actor) -> (),
	clearActors: () -> (),
	setDispatchHandler: (handler: ((actor: Actor, payload: WorkerBatchPayload) -> boolean)?) -> (),
	completeWorkerBatch: (batchId: number, batchResults: { SlotStepOutput }) -> (),
	reconstructGrids: (job: WorkerBatchJob) -> (HitboxGridModule.HitboxGrid, WorldGridModule.WorldGrid),
	evaluateWorkerJob: (
		job: WorkerBatchJob,
		hitboxGrid: HitboxGridModule.HitboxGrid?,
		worldGrid: WorldGridModule.WorldGrid?,
		collision: SweptCollisionModule.SweptCollision?,
		raycastFn: SweptCollisionModule.RaycastHook?
	) -> { SlotStepOutput },
	buildWorkerJobs: (
		entityStore: EntityStoreModule.EntityStore,
		dt: number,
		chunkSize: number,
		hitboxGrid: HitboxGridModule.HitboxGrid?,
		worldGrid: WorldGridModule.WorldGrid?
	) -> { WorkerBatchJob },
	applyWorkerResults: (
		entityStore: EntityStoreModule.EntityStore,
		results: { SlotStepOutput },
		onHit: ((slot: number, gen: number, hit: Types.HitCandidate) -> ())?,
		onExpire: ((slot: number, gen: number) -> ())?,
		onTerminate: ((slot: number, gen: number) -> ())?
	) -> (),
	stepWithActors: (
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		dt: number,
		onHit: ((slot: number, gen: number, hit: Types.HitCandidate) -> ())?,
		onExpire: ((slot: number, gen: number) -> ())?,
		raycastFn: SweptCollisionModule.RaycastHook?,
		onTerminate: ((slot: number, gen: number) -> ())?,
		chunkSize: number?,
		raycastFilter: { Instance }?
	) -> number,
	stepSerial: (
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		dt: number,
		onHit: ((slot: number, gen: number, hit: Types.HitCandidate) -> ())?,
		onExpire: ((slot: number, gen: number) -> ())?,
		raycastFn: SweptCollisionModule.RaycastHook?,
		onTerminate: ((slot: number, gen: number) -> ())?
	) -> number,
}

export type StepperConfig = {
	useActors: boolean?,
	actorChunkSize: number?,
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
}

type HitCallback = (slot: number, gen: number, hit: Types.HitCandidate) -> ()
type LifecycleCallback = (slot: number, gen: number) -> ()

type SubstepHitFn = (
	hc: Types.HitCandidate,
	consumedRicochet: boolean,
	consumedPiercing: boolean,
	nextIgnoreId: number
) -> boolean

type SubstepBoundsFn = (
	subA: number,
	subB: number,
	subPtA: vector,
	subPtB: vector
) -> ()

type SubstepLoopConfig = {
	collision: SweptCollisionModule.SweptCollision,
	hitboxGrid: HitboxGridModule.HitboxGrid,
	worldGrid: WorldGridModule.WorldGrid,
	raycastFn: SweptCollisionModule.RaycastHook?,
	stepDt: number,
	pFlags: number,
	projRad: number,
	castShape: SweptCollisionModule.CastShape?,
	castSize: vector?,
	hasDynamic: boolean,
	maxChord: number,
	sagEps: number,
	capSplits: number,
	pCap: number,
	rCap: number,
	reEps: number,
	x0: number,
	y0: number,
	z0: number,
	vx0: number,
	vy0: number,
	vz0: number,
	gx: number,
	gy: number,
	gz: number,
	k: number,
	startTime: number,
	spanTStart: number,
	spanTEnd: number,
	curX: number,
	curY: number,
	curZ: number,
	ignoreId: number,
	collectHits: boolean,
	onSubstepHit: SubstepHitFn?,
	onSubstepBounds: SubstepBoundsFn?,
}

type SubstepLoopResult = {
	endX: number,
	endY: number,
	endZ: number,
	x0: number,
	y0: number,
	z0: number,
	vx0: number,
	vy0: number,
	vz0: number,
	startTime: number,
	rebased: boolean,
	terminated: boolean,
	trapped: boolean,
	settled: boolean,
	pierceUsed: number,
	ricochetUsed: number,
	hits: { Types.HitCandidate },
}

type HopState = {
	x0: number,
	y0: number,
	z0: number,
	vx0: number,
	vy0: number,
	vz0: number,
	startTime: number,
	curX: number,
	curY: number,
	curZ: number,
	ignoreId: number,
	pierceRem: number,
	ricochetRem: number,
	rebased: boolean,
	terminated: boolean,
	splitIdx: number,
	totalSplits: number,
	advancedSubTime: number,
	activeSpan: SweptCollisionModule.SegmentSpan?,
}

local MAX_SUBSTEP_HOPS = 8
local MAX_SPAN_HOPS = 64
local MIN_TIME_ADVANCE = 1e-7

local CYCLE_WINDOW = 16
local CYCLE_EPSILON = 1e-6

type RebaseCycleState = {
	seen: { number },
	count: number,
}

local function newRebaseCycleState(): RebaseCycleState
	return {
		seen = table.create(CYCLE_WINDOW * 6, 0),
		count = 0,
	}
end

local function detectRebaseCycle(hop: HopState, state: RebaseCycleState): boolean
	local x0, y0, z0 = hop.x0, hop.y0, hop.z0
	local vx0, vy0, vz0 = hop.vx0, hop.vy0, hop.vz0
	local seen = state.seen
	local count = state.count
	local oldest = if count > CYCLE_WINDOW then count - CYCLE_WINDOW else 0
	for s = oldest, count - 1 do
		local o = (s % CYCLE_WINDOW) * 6
		if math.abs(seen[o + 1] - x0) <= CYCLE_EPSILON
			and math.abs(seen[o + 2] - y0) <= CYCLE_EPSILON
			and math.abs(seen[o + 3] - z0) <= CYCLE_EPSILON
			and math.abs(seen[o + 4] - vx0) <= CYCLE_EPSILON
			and math.abs(seen[o + 5] - vy0) <= CYCLE_EPSILON
			and math.abs(seen[o + 6] - vz0) <= CYCLE_EPSILON
		then
			return true
		end
	end
	local w = (count % CYCLE_WINDOW) * 6
	seen[w + 1] = x0
	seen[w + 2] = y0
	seen[w + 3] = z0
	seen[w + 4] = vx0
	seen[w + 5] = vy0
	seen[w + 6] = vz0
	state.count = count + 1
	return false
end

local function invokeHit(cb: HitCallback?, slot: number, gen: number, hit: Types.HitCandidate): ()
	if cb ~= nil then
		local fn: HitCallback = cb
		fn(slot, gen, hit)
	end
end

local function invokeLifecycle(cb: LifecycleCallback?, slot: number, gen: number): ()
	if cb ~= nil then
		local fn: LifecycleCallback = cb
		fn(slot, gen)
	end
end

type LoopScratch = {
	cfg: SubstepLoopConfig,
	result: SubstepLoopResult,
	hop: HopState,
	substepSpan: SweptCollisionModule.SegmentSpan,
	rebaseSpan: SweptCollisionModule.SegmentSpan,
	cycle: RebaseCycleState,
}

local EMPTY_HITS: { Types.HitCandidate } = {}

local function newSpanBuffer(): SweptCollisionModule.SegmentSpan
	return {
		ax = 0,
		ay = 0,
		az = 0,
		bx = 0,
		by = 0,
		bz = 0,
		tStart = 0,
		tEnd = 0,
		projRadius = 0,
		castShape = nil,
		castSize = nil,
		ignoreTargetId = 0,
		hasDynamicWorld = false,
	}
end

local function newLoopScratch(): LoopScratch
	return {
		cfg = {
			collision = nil :: any,
			hitboxGrid = nil :: any,
			worldGrid = nil :: any,
			raycastFn = nil,
			stepDt = 0,
			pFlags = 0,
			projRad = 0,
			castShape = nil,
			castSize = nil,
			hasDynamic = false,
			maxChord = 0,
			sagEps = 0,
			capSplits = 0,
			pCap = 0,
			rCap = 0,
			reEps = 0,
			x0 = 0,
			y0 = 0,
			z0 = 0,
			vx0 = 0,
			vy0 = 0,
			vz0 = 0,
			gx = 0,
			gy = 0,
			gz = 0,
			k = 0,
			startTime = 0,
			spanTStart = 0,
			spanTEnd = 0,
			curX = 0,
			curY = 0,
			curZ = 0,
			ignoreId = 0,
			collectHits = false,
			onSubstepHit = nil,
			onSubstepBounds = nil,
		},
		result = {
			endX = 0,
			endY = 0,
			endZ = 0,
			x0 = 0,
			y0 = 0,
			z0 = 0,
			vx0 = 0,
			vy0 = 0,
			vz0 = 0,
			startTime = 0,
			rebased = false,
			terminated = false,
			trapped = false,
			settled = false,
			pierceUsed = 0,
			ricochetUsed = 0,
			hits = EMPTY_HITS,
		},
		hop = {
			x0 = 0,
			y0 = 0,
			z0 = 0,
			vx0 = 0,
			vy0 = 0,
			vz0 = 0,
			startTime = 0,
			curX = 0,
			curY = 0,
			curZ = 0,
			ignoreId = 0,
			pierceRem = 0,
			ricochetRem = 0,
			rebased = false,
			terminated = false,
			splitIdx = 0,
			totalSplits = 1,
			advancedSubTime = 0,
			activeSpan = nil,
		},
		substepSpan = newSpanBuffer(),
		rebaseSpan = newSpanBuffer(),
		cycle = newRebaseCycleState(),
	}
end

local function computeSubstepBounds(
	hop: HopState,
	cfg: SubstepLoopConfig,
	cursorTime: number,
	spanTEnd: number,
	firstPtA: vector,
	firstPtB: vector
): (number, number, vector, vector, number)
	local spanDuration = spanTEnd - cursorTime
	if hop.splitIdx == 0 then
		local gSq = cfg.gx * cfg.gx + cfg.gy * cfg.gy + cfg.gz * cfg.gz
		local vSq = hop.vx0 * hop.vx0 + hop.vy0 * hop.vy0 + hop.vz0 * hop.vz0
		local dt2 = spanDuration * spanDuration
		local sSplits = 1
		if 0.03125 * (gSq + cfg.k * cfg.k * vSq) * dt2 * dt2 > cfg.sagEps * cfg.sagEps then
			local accelBound = math.sqrt(gSq) + math.abs(cfg.k) * math.sqrt(vSq)
			sSplits = CurvatureBound.computeSplits(accelBound, spanDuration, cfg.sagEps, cfg.capSplits)
		end
		local cSplits = CurvatureBound.chordSplits(
			firstPtA.x,
			firstPtA.y,
			firstPtA.z,
			firstPtB.x,
			firstPtB.y,
			firstPtB.z,
			cfg.maxChord,
			cfg.capSplits
		)
		hop.totalSplits = math.max(1, sSplits, cSplits)
	end

	local totalSplits = hop.totalSplits
	hop.splitIdx += 1
	local remSplits = totalSplits - hop.splitIdx + 1
	local subDt = spanDuration / (if remSplits > 0 then remSplits else 1)
	local subA = cursorTime
	local subB = if hop.splitIdx >= totalSplits then spanTEnd else cursorTime + subDt

	if hop.splitIdx == 1 and totalSplits == 1 then
		return subA, subB, firstPtA, firstPtB, totalSplits
	end
	local subPtA = ClosedFormLTI.evalPos(
		hop.x0,
		hop.y0,
		hop.z0,
		hop.vx0,
		hop.vy0,
		hop.vz0,
		cfg.gx,
		cfg.gy,
		cfg.gz,
		cfg.k,
		subA - hop.startTime
	)
	local subPtB = ClosedFormLTI.evalPos(
		hop.x0,
		hop.y0,
		hop.z0,
		hop.vx0,
		hop.vy0,
		hop.vz0,
		cfg.gx,
		cfg.gy,
		cfg.gz,
		cfg.k,
		subB - hop.startTime
	)
	return subA, subB, subPtA, subPtB, totalSplits
end

local function applyCollisionBudgets(
	hop: HopState,
	cfg: SubstepLoopConfig,
	collisionRes: SweptCollisionModule.CollisionStepResult,
	hits: { Types.HitCandidate }
): (boolean, boolean, { Types.HitCandidate })
	local hc = collisionRes.hit
	if hc ~= nil and hc.targetId ~= 0 then
		hop.ignoreId = hc.targetId
	end

	local consumedRicochet = collisionRes.consumeRicochet and hop.ricochetRem > 0
	local pierceCost = collisionRes.pierceCost
	local consumedPiercing = collisionRes.consumePiercing and hop.pierceRem >= pierceCost
	if consumedPiercing then
		hop.pierceRem -= pierceCost
	end
	if consumedRicochet then
		hop.ricochetRem -= 1
	end

	if hc ~= nil then
		if cfg.collectHits then
			if hits == EMPTY_HITS then
				hits = { hc }
			else
				hits[#hits + 1] = hc
			end
		end
		if cfg.onSubstepHit ~= nil then
			local hitFn: SubstepHitFn = cfg.onSubstepHit
			if hitFn(hc, consumedRicochet, consumedPiercing, hop.ignoreId) then
				hop.terminated = true
				hop.activeSpan = nil
				return consumedRicochet, consumedPiercing, hits
			end
		end
	end

	return consumedRicochet, consumedPiercing, hits
end

local function applyRicochetRebase(
	hop: HopState,
	cfg: SubstepLoopConfig,
	rebaseSpan: SweptCollisionModule.SegmentSpan,
	hc: Types.HitCandidate,
	continueSpan: SweptCollisionModule.SegmentSpan?,
	subB: number
): ()
	local vHit = ClosedFormLTI.evalVel(
		hop.vx0,
		hop.vy0,
		hop.vz0,
		cfg.gx,
		cfg.gy,
		cfg.gz,
		cfg.k,
		hc.tHit - hop.startTime
	)
	local nx, ny, nz = hc.normal.x, hc.normal.y, hc.normal.z
	local nLenSq = nx * nx + ny * ny + nz * nz
	if nLenSq > 1e-12 then
		local invN = 1 / math.sqrt(nLenSq)
		nx *= invN
		ny *= invN
		nz *= invN
	else
		nx, ny, nz = 0, 1, 0
	end

	local dotVN = vHit.x * nx + vHit.y * ny + vHit.z * nz
	hop.vx0 = vHit.x - 2 * dotVN * nx
	hop.vy0 = vHit.y - 2 * dotVN * ny
	hop.vz0 = vHit.z - 2 * dotVN * nz

	hop.x0 = hc.position.x + nx * cfg.reEps
	hop.y0 = hc.position.y + ny * cfg.reEps
	hop.z0 = hc.position.z + nz * cfg.reEps
	hop.startTime = hc.tHit
	hop.rebased = true
	hop.curX = hop.x0
	hop.curY = hop.y0
	hop.curZ = hop.z0

	local rebasedEndTime = if continueSpan ~= nil then continueSpan.tEnd else subB
	hop.advancedSubTime = rebasedEndTime
	if rebasedEndTime > hc.tHit then
		local remDt = rebasedEndTime - hc.tHit
		local pRebaseA = ClosedFormLTI.evalPos(hop.x0, hop.y0, hop.z0, hop.vx0, hop.vy0, hop.vz0, cfg.gx, cfg.gy, cfg.gz, cfg.k, 0)
		local pRebaseB = ClosedFormLTI.evalPos(hop.x0, hop.y0, hop.z0, hop.vx0, hop.vy0, hop.vz0, cfg.gx, cfg.gy, cfg.gz, cfg.k, remDt)
		rebaseSpan.ax = pRebaseA.x
		rebaseSpan.ay = pRebaseA.y
		rebaseSpan.az = pRebaseA.z
		rebaseSpan.bx = pRebaseB.x
		rebaseSpan.by = pRebaseB.y
		rebaseSpan.bz = pRebaseB.z
		rebaseSpan.tStart = hc.tHit
		rebaseSpan.tEnd = rebasedEndTime
		rebaseSpan.projRadius = cfg.projRad
		rebaseSpan.castShape = cfg.castShape
		rebaseSpan.castSize = cfg.castSize
		rebaseSpan.ignoreTargetId = if hc.hitKind == "Hitbox" then hc.targetId else hop.ignoreId
		rebaseSpan.hasDynamicWorld = cfg.hasDynamic
		hop.activeSpan = rebaseSpan
		hop.splitIdx = 0
	else
		hop.activeSpan = nil
	end
end

local function runSpanSubstepLoop(cfg: SubstepLoopConfig, scratch: LoopScratch): SubstepLoopResult
	local hop = scratch.hop
	hop.x0 = cfg.x0
	hop.y0 = cfg.y0
	hop.z0 = cfg.z0
	hop.vx0 = cfg.vx0
	hop.vy0 = cfg.vy0
	hop.vz0 = cfg.vz0
	hop.startTime = cfg.startTime
	hop.curX = cfg.curX
	hop.curY = cfg.curY
	hop.curZ = cfg.curZ
	hop.ignoreId = cfg.ignoreId
	hop.pierceRem = cfg.pCap
	hop.ricochetRem = cfg.rCap
	hop.rebased = false
	hop.terminated = false
	hop.splitIdx = 0
	hop.advancedSubTime = cfg.spanTStart
	hop.activeSpan = nil

	local hits: { Types.HitCandidate } = EMPTY_HITS
	local cursorTime = cfg.spanTStart
	local spanTEnd = cfg.spanTEnd
	local substepSpan = scratch.substepSpan
	local rebaseSpan = scratch.rebaseSpan
	local spanHops = 0
	local trapped = false
	local settled = false
	local cycleState = scratch.cycle
	cycleState.count = 0

	while cursorTime < spanTEnd and not hop.terminated do
		local firstPtA = if hop.splitIdx == 0
			then (if cursorTime == hop.startTime
				then vector.create(hop.x0, hop.y0, hop.z0)
				else ClosedFormLTI.evalPos(hop.x0, hop.y0, hop.z0, hop.vx0, hop.vy0, hop.vz0, cfg.gx, cfg.gy, cfg.gz, cfg.k, cursorTime - hop.startTime))
			else vector.zero
		local firstPtB = if hop.splitIdx == 0
			then ClosedFormLTI.evalPos(hop.x0, hop.y0, hop.z0, hop.vx0, hop.vy0, hop.vz0, cfg.gx, cfg.gy, cfg.gz, cfg.k, spanTEnd - hop.startTime)
			else vector.zero

		local subA, subB, subPtA, subPtB, _ = computeSubstepBounds(hop, cfg, cursorTime, spanTEnd, firstPtA, firstPtB)

		substepSpan.ax = subPtA.x
		substepSpan.ay = subPtA.y
		substepSpan.az = subPtA.z
		substepSpan.bx = subPtB.x
		substepSpan.by = subPtB.y
		substepSpan.bz = subPtB.z
		substepSpan.tStart = subA
		substepSpan.tEnd = subB
		substepSpan.projRadius = cfg.projRad
		substepSpan.castShape = cfg.castShape
		substepSpan.castSize = cfg.castSize
		substepSpan.ignoreTargetId = hop.ignoreId
		substepSpan.hasDynamicWorld = cfg.hasDynamic

		hop.activeSpan = substepSpan
		hop.advancedSubTime = subB

		local hops = 0
		local subCursor = subA
		while hop.activeSpan ~= nil and hops < MAX_SUBSTEP_HOPS do
			hops += 1
			local currentSpan: SweptCollisionModule.SegmentSpan = hop.activeSpan
			local collisionRes = cfg.collision.evaluateSpan(
				currentSpan,
				cfg.hitboxGrid,
				cfg.worldGrid,
				cfg.stepDt,
				cfg.pFlags,
				hop.pierceRem,
				hop.ricochetRem,
				cfg.reEps,
				cfg.raycastFn
			)

			local consumedRicochet, consumedPiercing
			consumedRicochet, consumedPiercing, hits = applyCollisionBudgets(hop, cfg, collisionRes, hits)
			if hop.terminated then
				break
			end

			local hc = collisionRes.hit
			local continueSpan = collisionRes.continueSpan
			if consumedRicochet and hc ~= nil then
				applyRicochetRebase(hop, cfg, rebaseSpan, hc, continueSpan, subB)
				if detectRebaseCycle(hop, cycleState) then
					hop.vx0, hop.vy0, hop.vz0 = 0, 0, 0
					hop.curX, hop.curY, hop.curZ = hop.x0, hop.y0, hop.z0
					hop.activeSpan = nil
					settled = true
					break
				end
				subCursor = hop.startTime
			elseif continueSpan ~= nil then
				hop.curX = continueSpan.bx
				hop.curY = continueSpan.by
				hop.curZ = continueSpan.bz
				if continueSpan.tStart <= subCursor then
					local nudgedStart = math.min(subB, subCursor + MIN_TIME_ADVANCE)
					if nudgedStart >= continueSpan.tEnd then
						hop.activeSpan = nil
						hop.advancedSubTime = subB
					else
						continueSpan.tStart = nudgedStart
						subCursor = nudgedStart
						hop.activeSpan = continueSpan
						hop.advancedSubTime = continueSpan.tEnd
					end
				else
					subCursor = continueSpan.tStart
					hop.activeSpan = continueSpan
					hop.advancedSubTime = continueSpan.tEnd
				end
			else
				if hc ~= nil and not consumedPiercing and not consumedRicochet then
					hop.curX = hc.position.x
					hop.curY = hc.position.y
					hop.curZ = hc.position.z
					hop.terminated = true
				else
					hop.curX = subPtB.x
					hop.curY = subPtB.y
					hop.curZ = subPtB.z
				end
				hop.activeSpan = nil
			end
		end

		spanHops += hops
		local pending = hop.activeSpan
		if pending ~= nil and not hop.terminated then
			local resumeTime = if pending.tStart > cursorTime
				then pending.tStart
				else math.min(spanTEnd, cursorTime + MIN_TIME_ADVANCE)
			if spanHops < MAX_SPAN_HOPS and resumeTime < spanTEnd then
				hop.advancedSubTime = resumeTime
				hop.splitIdx = 0
			elseif resumeTime >= spanTEnd then
				hop.activeSpan = nil
				hop.advancedSubTime = spanTEnd
			else
				trapped = true
			end
		end

		if cfg.onSubstepBounds ~= nil then
			local boundsFn: SubstepBoundsFn = cfg.onSubstepBounds
			boundsFn(subA, subB, subPtA, subPtB)
		end

		if trapped or settled then
			break
		end

		cursorTime = if hop.advancedSubTime > cursorTime
			then hop.advancedSubTime
			else math.min(spanTEnd, cursorTime + MIN_TIME_ADVANCE)
	end

	local result = scratch.result
	result.endX = hop.curX
	result.endY = hop.curY
	result.endZ = hop.curZ
	result.x0 = hop.x0
	result.y0 = hop.y0
	result.z0 = hop.z0
	result.vx0 = hop.vx0
	result.vy0 = hop.vy0
	result.vz0 = hop.vz0
	result.startTime = hop.startTime
	result.rebased = hop.rebased
	result.terminated = hop.terminated
	result.trapped = trapped
	result.settled = settled
	result.pierceUsed = cfg.pCap - hop.pierceRem
	result.ricochetUsed = cfg.rCap - hop.ricochetRem
	result.hits = hits
	return result
end

local StepperModule = {}

function StepperModule.new(config: StepperConfig?): Stepper
	local cfg: StepperConfig = config or {}
	local dispatchHandler: ((actor: Actor, payload: WorkerBatchPayload) -> boolean)? = nil

	type ActiveBarrier = {
		tickId: number,
		remaining: number,
		completedBatchIds: { [number]: boolean },
		results: { [number]: { SlotStepOutput } },
		jobIds: { [number]: boolean },
		entityStore: EntityStoreModule.EntityStore,
		onHit: HitCallback?,
		onExpire: LifecycleCallback?,
		onTerminate: LifecycleCallback?,
		event: BindableEvent,
	}

	local pooledBarrierEvent = Instance.new("BindableEvent")
	local activeBarrier: ActiveBarrier? = nil
	local pendingCarryDt = 0
	local nextBatchId = 0
	local defaultCollision = SweptCollisionModule.new()
	local loopScratch = newLoopScratch()

	local self: Stepper = {
		now = if cfg.initialTime ~= nil then cfg.initialTime else os.clock(),
		tickId = 0,
		useActors = if cfg.useActors ~= nil then cfg.useActors else false,
		actors = {},
		pool = nil,
		actorChunkSize = if cfg.actorChunkSize ~= nil and cfg.actorChunkSize > 0 then cfg.actorChunkSize else 256,
		maxChordLength = if cfg.maxChordLength ~= nil then cfg.maxChordLength else 64,
		sagittaEpsilon = if cfg.sagittaEpsilon ~= nil then cfg.sagittaEpsilon else 0.05,
		maxSplits = if cfg.maxSplits ~= nil then cfg.maxSplits else 8,
		pierceCap = if cfg.pierceCap ~= nil then cfg.pierceCap else 4,
		ricochetCap = if cfg.ricochetCap ~= nil then cfg.ricochetCap else 3,
		reentryEpsilon = if cfg.reentryEpsilon ~= nil then cfg.reentryEpsilon else 1e-3,
		defaultProjRadius = if cfg.defaultProjRadius ~= nil then cfg.defaultProjRadius else 0,
		defaultCastShape = (
			if cfg.defaultCastShape ~= nil then cfg.defaultCastShape else "Spherecast"
		) :: SweptCollisionModule.CastShape,
		defaultCastSize = cfg.defaultCastSize,
		setClock = nil :: any,
		advanceClock = nil :: any,
		registerActor = nil :: any,
		clearActors = nil :: any,
		setDispatchHandler = nil :: any,
		completeWorkerBatch = nil :: any,
		reconstructGrids = nil :: any,
		evaluateWorkerJob = nil :: any,
		buildWorkerJobs = nil :: any,
		applyWorkerResults = nil :: any,
		stepWithActors = nil :: any,
		stepSerial = nil :: any,
	}

	local function setClock(timestamp: number): ()
		self.now = timestamp
	end

	local function advanceClock(dt: number): number
		local stepDt = if dt > 0 then dt else 0
		self.now += stepDt
		self.tickId += 1
		return self.now
	end

	local function registerActor(actor: Actor): ()
		for i = 1, #self.actors do
			if self.actors[i] == actor then
				return
			end
		end
		table.insert(self.actors, actor)
	end

	local function clearActors(): ()
		table.clear(self.actors)
	end

	local function setDispatchHandler(handler: ((actor: Actor, payload: WorkerBatchPayload) -> boolean)?): ()
		dispatchHandler = handler
	end

	local cachedTickId = -1
	local cachedHbGrid: HitboxGridModule.HitboxGrid? = nil
	local cachedWorldGrid: WorldGridModule.WorldGrid? = nil

	local function reconstructGrids(job: WorkerBatchJob): (HitboxGridModule.HitboxGrid, WorldGridModule.WorldGrid)
		if cachedTickId == job.tickId and cachedHbGrid ~= nil and cachedWorldGrid ~= nil then
			return cachedHbGrid, cachedWorldGrid
		end
		local hbGrid = HitboxGridModule.new((job.hitboxCellSize :: number?) or 16)
		local wGrid = WorldGridModule.new((job.worldCellSize :: number?) or 32)
		if job.hitboxRecords ~= nil then
			for i = 1, #job.hitboxRecords do
				hbGrid.upsert(job.hitboxRecords[i])
			end
		end
		if job.staticBoxes ~= nil then
			for i = 1, #job.staticBoxes do
				local box = job.staticBoxes[i]
				wGrid.markStaticBounds(
					vector.create(box.minX, box.minY, box.minZ),
					vector.create(box.maxX, box.maxY, box.maxZ)
				)
			end
		end
		if job.hitboxRecords ~= nil or job.staticBoxes ~= nil then
			cachedTickId = job.tickId
			cachedHbGrid = hbGrid
			cachedWorldGrid = wGrid
		end
		return hbGrid, wGrid
	end

	local function applyWorkerResults(
		entityStore: EntityStoreModule.EntityStore,
		results: { SlotStepOutput },
		onHit: HitCallback?,
		onExpire: LifecycleCallback?,
		onTerminate: LifecycleCallback?
	): ()
		local lastHitBuf = entityStore.lastHitTarget
		local pos0XBuf = entityStore.pos0X
		local pos0YBuf = entityStore.pos0Y
		local pos0ZBuf = entityStore.pos0Z
		local vel0XBuf = entityStore.vel0X
		local vel0YBuf = entityStore.vel0Y
		local vel0ZBuf = entityStore.vel0Z
		local t0Buf = entityStore.t0
		local gravXBuf = entityStore.gravX
		local gravYBuf = entityStore.gravY
		local gravZBuf = entityStore.gravZ
		local dragBuf = entityStore.drag
		local dbg: DebugSink? = getDebug()

		for i = 1, #results do
			local item = results[i]
			if entityStore.isAlive(item.slot, item.gen) then
				local off8 = item.slot * 8
				local off4 = item.slot * 4
				local hits = item.hits
				for h = 1, #hits do
					local hc = hits[h]
					if hc.targetId ~= 0 then
						buffer.writeu32(lastHitBuf, off4, hc.targetId)
					end
					if dbg ~= nil and dbg.getVerbosity() ~= "Off" then
						dbg.logHit(item.slot, tostring(hc.targetId), "worker_candidate", tostring(hc.hitKind), "worker_apply", false)
					end
					invokeHit(onHit, item.slot, item.gen, hc)
					if not entityStore.isAlive(item.slot, item.gen) or buffer.readf64(entityStore.tEnd, off8) == -math.huge then
						break
					end
				end
				if entityStore.isAlive(item.slot, item.gen) then
					if item.rebased
						and item.baseX ~= nil
						and item.baseY ~= nil
						and item.baseZ ~= nil
						and item.velX ~= nil
						and item.velY ~= nil
						and item.velZ ~= nil
						and item.tBase ~= nil
					then
						buffer.writef64(pos0XBuf, off8, item.baseX)
						buffer.writef64(pos0YBuf, off8, item.baseY)
						buffer.writef64(pos0ZBuf, off8, item.baseZ)
						buffer.writef64(vel0XBuf, off8, item.velX)
						buffer.writef64(vel0YBuf, off8, item.velY)
						buffer.writef64(vel0ZBuf, off8, item.velZ)
						buffer.writef64(t0Buf, off8, item.tBase)
					end

					if dbg ~= nil and dbg.getVerbosity() ~= "Off" then
						local tStart = buffer.readf64(t0Buf, off8)
						local elapsed = math.max(0, self.now - tStart)
						local anaPos = ClosedFormLTI.evalPos(
							buffer.readf64(pos0XBuf, off8),
							buffer.readf64(pos0YBuf, off8),
							buffer.readf64(pos0ZBuf, off8),
							buffer.readf64(vel0XBuf, off8),
							buffer.readf64(vel0YBuf, off8),
							buffer.readf64(vel0ZBuf, off8),
							buffer.readf32(gravXBuf, off4),
							buffer.readf32(gravYBuf, off4),
							buffer.readf32(gravZBuf, off4),
							buffer.readf32(dragBuf, off4),
							elapsed
						)
						local simCurr = vector.create(item.endX, item.endY, item.endZ)
						dbg.drawTrajectory(simCurr, simCurr, anaPos, anaPos)
					end

					if item.expired then
						if entityStore.free(item.slot, item.gen) then
							invokeLifecycle(onExpire, item.slot, item.gen)
						end
					elseif item.terminated == true then
						if entityStore.free(item.slot, item.gen) then
							invokeLifecycle(onTerminate, item.slot, item.gen)
						end
					end
				end
			end
		end
	end

	local function completeWorkerBatch(batchId: number, batchResults: { SlotStepOutput }): ()
		local barrier = activeBarrier
		if barrier == nil or not barrier.jobIds[batchId] or barrier.completedBatchIds[batchId] then
			return
		end
		barrier.completedBatchIds[batchId] = true
		barrier.results[batchId] = batchResults
		barrier.remaining = math.max(0, barrier.remaining - 1)
		if barrier.remaining <= 0 then
			barrier.event:Fire()
		end
	end

	local function evaluateWorkerJob(
		job: WorkerBatchJob,
		hitboxGrid: HitboxGridModule.HitboxGrid?,
		worldGrid: WorldGridModule.WorldGrid?,
		collision: SweptCollisionModule.SweptCollision?,
		raycastFn: SweptCollisionModule.RaycastHook?
	): { SlotStepOutput }
		local resolvedHitbox: HitboxGridModule.HitboxGrid
		local resolvedWorld: WorldGridModule.WorldGrid
		if hitboxGrid ~= nil and worldGrid ~= nil then
			resolvedHitbox = hitboxGrid
			resolvedWorld = worldGrid
		else
			local recHb, recWorld = reconstructGrids(job)
			resolvedHitbox = hitboxGrid or recHb
			resolvedWorld = worldGrid or recWorld
		end
		local resolvedCollision = collision or defaultCollision

		local count = #job.slots
		local outputs: { SlotStepOutput } = {}
        local sink = DebugModule
        local keepAll = sink ~= nil and sink.getVerbosity() ~= "Off"
		local maxChord = self.maxChordLength
		local sagEps = self.sagittaEpsilon
		local capSplits = self.maxSplits
		local stepDt = job.dt
		local pCap = job.pierceCap
		local rCap = job.ricochetCap
		local reEps = job.reentryEpsilon
		local fallbackShape: SweptCollisionModule.CastShape = self.defaultCastShape
		local fallbackSize = self.defaultCastSize

		local hasLtiState = job.baseXs ~= nil
			and job.baseYs ~= nil
			and job.baseZs ~= nil
			and job.velXs ~= nil
			and job.velYs ~= nil
			and job.velZs ~= nil
			and job.drags ~= nil
			and job.gravXs ~= nil
			and job.gravYs ~= nil
			and job.gravZs ~= nil
			and job.tBases ~= nil

		for i = 1, count do
			local slot = job.slots[i]
			local gen = job.gens[i]
			local spanTStart = job.tStarts[i]
			local spanTEnd = job.tEnds[i]
			local pFlags = job.flagsList[i]
			local projRad = job.projRadii[i]
			local shapeVal: SweptCollisionModule.CastShape? = if job.castShapes ~= nil
				then ((job.castShapes :: { any })[i] :: SweptCollisionModule.CastShape)
				else fallbackShape
			local sizeVal: vector? = if job.castSizes ~= nil then (job.castSizes :: { vector? })[i] else fallbackSize
			local hasDynamic = job.hasDynamicList[i]

			local x0 = if hasLtiState then (job.baseXs :: { number })[i] else job.startXs[i]
			local y0 = if hasLtiState then (job.baseYs :: { number })[i] else job.startYs[i]
			local z0 = if hasLtiState then (job.baseZs :: { number })[i] else job.startZs[i]
			local vx0 = if hasLtiState then (job.velXs :: { number })[i] else (job.endXs[i] - job.startXs[i]) / math.max(spanTEnd - spanTStart, 1e-6)
			local vy0 = if hasLtiState then (job.velYs :: { number })[i] else (job.endYs[i] - job.startYs[i]) / math.max(spanTEnd - spanTStart, 1e-6)
			local vz0 = if hasLtiState then (job.velZs :: { number })[i] else (job.endZs[i] - job.startZs[i]) / math.max(spanTEnd - spanTStart, 1e-6)
			local k = if hasLtiState then (job.drags :: { number })[i] else 0
			local gx = if hasLtiState then (job.gravXs :: { number })[i] else 0
			local gy = if hasLtiState then (job.gravYs :: { number })[i] else 0
			local gz = if hasLtiState then (job.gravZs :: { number })[i] else 0
			local startTime = if hasLtiState then (job.tBases :: { number })[i] else spanTStart

			local loopCfg = loopScratch.cfg
			loopCfg.collision = resolvedCollision
			loopCfg.hitboxGrid = resolvedHitbox
			loopCfg.worldGrid = resolvedWorld
			loopCfg.raycastFn = raycastFn
			loopCfg.stepDt = stepDt
			loopCfg.pFlags = pFlags
			loopCfg.projRad = projRad
			loopCfg.castShape = shapeVal
			loopCfg.castSize = sizeVal
			loopCfg.hasDynamic = hasDynamic
			loopCfg.maxChord = maxChord
			loopCfg.sagEps = sagEps
			loopCfg.capSplits = capSplits
			loopCfg.pCap = pCap
			loopCfg.rCap = rCap
			loopCfg.reEps = reEps
			loopCfg.x0 = x0
			loopCfg.y0 = y0
			loopCfg.z0 = z0
			loopCfg.vx0 = vx0
			loopCfg.vy0 = vy0
			loopCfg.vz0 = vz0
			loopCfg.gx = gx
			loopCfg.gy = gy
			loopCfg.gz = gz
			loopCfg.k = k
			loopCfg.startTime = startTime
			loopCfg.spanTStart = spanTStart
			loopCfg.spanTEnd = spanTEnd
			loopCfg.curX = job.startXs[i]
			loopCfg.curY = job.startYs[i]
			loopCfg.curZ = job.startZs[i]
			loopCfg.ignoreId = job.ignoreTargets[i]
			loopCfg.collectHits = true
			loopCfg.onSubstepHit = nil
			loopCfg.onSubstepBounds = nil

			local res = runSpanSubstepLoop(loopCfg, loopScratch)
            
			if keepAll or #res.hits > 0 or res.rebased or res.trapped then
	outputs[#outputs + 1] = {
				slot = slot,
				gen = gen,
				endX = res.endX,
				endY = res.endY,
				endZ = res.endZ,
				expired = res.trapped,
				settled = res.settled,
				terminated = res.terminated,
				hits = res.hits,
				pierceUsed = res.pierceUsed,
				ricochetUsed = res.ricochetUsed,
				rebased = res.rebased,
				baseX = if res.rebased then res.x0 else nil,
				baseY = if res.rebased then res.y0 else nil,
				baseZ = if res.rebased then res.z0 else nil,
				velX = if res.rebased then res.vx0 else nil,
				velY = if res.rebased then res.vy0 else nil,
				velZ = if res.rebased then res.vz0 else nil,
				tBase = if res.rebased then res.startTime else nil,
			}
		end
	end

		return outputs
	end

	local function buildWorkerJobs(
		entityStore: EntityStoreModule.EntityStore,
		dt: number,
		chunkSize: number,
		hitboxGrid: HitboxGridModule.HitboxGrid?,
		worldGrid: WorldGridModule.WorldGrid?
	): { WorkerBatchJob }
		local stepDt = if dt > 0 then dt else 0
		local size = if chunkSize > 0 then chunkSize else self.actorChunkSize
		local activeCount = entityStore.activeCount
		local jobs: { WorkerBatchJob } = {}
		if activeCount <= 0 or stepDt <= 0 then
			return jobs
		end

		local tCurr = self.now
		local tPrev = tCurr - stepDt
		local currentTick = self.tickId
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
		local defaultRad = self.defaultProjRadius
		local defaultShape: SweptCollisionModule.CastShape = self.defaultCastShape
		local defaultSize = self.defaultCastSize
		local pCap = self.pierceCap
		local rCap = self.ricochetCap
		local reEps = self.reentryEpsilon

		local hbAny: any = hitboxGrid
		local wgAny: any = worldGrid
		local hbCellSize: number? = if hbAny ~= nil and type(hbAny.cellSize) == "number" then hbAny.cellSize else nil
		local wgCellSize: number? = if wgAny ~= nil and type(wgAny.cellSize) == "number" then wgAny.cellSize else nil
		local hbRecords: { Types.HitboxRecord }? = if hbAny ~= nil and type(hbAny.getAll) == "function" then (hbAny.getAll :: any)() else nil
		local staticBoxes: { SerializedStaticBox }? = if wgAny ~= nil and type(wgAny.getStaticBounds) == "function"
			then (wgAny.getStaticBounds :: any)()
			else nil

		local cursor = 0

		while cursor < activeCount do
			nextBatchId += 1
			local limit = cursor + size
			if limit > activeCount then
				limit = activeCount
			end
			local chunkLen = limit - cursor

			local slots: { number } = table.create(chunkLen) :: any
			local gens: { number } = table.create(chunkLen) :: any
			local startXs: { number } = table.create(chunkLen) :: any
			local startYs: { number } = table.create(chunkLen) :: any
			local startZs: { number } = table.create(chunkLen) :: any
			local endXs: { number } = table.create(chunkLen) :: any
			local endYs: { number } = table.create(chunkLen) :: any
			local endZs: { number } = table.create(chunkLen) :: any
			local tStarts: { number } = table.create(chunkLen) :: any
			local tEnds: { number } = table.create(chunkLen) :: any
			local flagsList: { number } = table.create(chunkLen) :: any
			local projRadii: { number } = table.create(chunkLen) :: any
			local castShapes: { any } = table.create(chunkLen) :: any
			local castSizes: { vector? } = table.create(chunkLen) :: any
			local ignoreTargets: { number } = table.create(chunkLen) :: any
			local hasDynamicList: { boolean } = table.create(chunkLen) :: any
			local baseXs: { number } = table.create(chunkLen) :: any
			local baseYs: { number } = table.create(chunkLen) :: any
			local baseZs: { number } = table.create(chunkLen) :: any
			local velXs: { number } = table.create(chunkLen) :: any
			local velYs: { number } = table.create(chunkLen) :: any
			local velZs: { number } = table.create(chunkLen) :: any
			local drags: { number } = table.create(chunkLen) :: any
			local gravXs: { number } = table.create(chunkLen) :: any
			local gravYs: { number } = table.create(chunkLen) :: any
			local gravZs: { number } = table.create(chunkLen) :: any
			local tBases: { number } = table.create(chunkLen) :: any

			local countInJob = 0
			for d = cursor, limit - 1 do
				local slot = buffer.readu32(denseBuf, d * 4)
				local off8 = slot * 8
				local off4 = slot * 4
				local off2 = slot * 2

				local startTime = buffer.readf64(t0Buf, off8)
				local endTime = buffer.readf64(tEndBuf, off8)
				if tCurr > startTime and tPrev < endTime then
					local segT0 = if tPrev > startTime then tPrev - startTime else 0
					local segT1 = if tCurr < endTime then tCurr - startTime else endTime - startTime
					if segT1 > segT0 then
						local x0 = buffer.readf64(pos0XBuf, off8)
						local y0 = buffer.readf64(pos0YBuf, off8)
						local z0 = buffer.readf64(pos0ZBuf, off8)
						local vx0 = buffer.readf64(vel0XBuf, off8)
						local vy0 = buffer.readf64(vel0YBuf, off8)
						local vz0 = buffer.readf64(vel0ZBuf, off8)
						local k = buffer.readf32(dragBuf, off4)
						local gx = buffer.readf32(gravXBuf, off4)
						local gy = buffer.readf32(gravYBuf, off4)
						local gz = buffer.readf32(gravZBuf, off4)
						local pFlags = buffer.readu16(flagsBuf, off2)

						local pA = ClosedFormLTI.evalPos(x0, y0, z0, vx0, vy0, vz0, gx, gy, gz, k, segT0)
						local pB = ClosedFormLTI.evalPos(x0, y0, z0, vx0, vy0, vz0, gx, gy, gz, k, segT1)

						countInJob += 1
						slots[countInJob] = slot
						gens[countInJob] = buffer.readu32(genBuf, off4)
						startXs[countInJob] = pA.x
						startYs[countInJob] = pA.y
						startZs[countInJob] = pA.z
						endXs[countInJob] = pB.x
						endYs[countInJob] = pB.y
						endZs[countInJob] = pB.z
						tStarts[countInJob] = if tPrev > startTime then tPrev else startTime
						tEnds[countInJob] = if tCurr < endTime then tCurr else endTime
						flagsList[countInJob] = pFlags
						projRadii[countInJob] = defaultRad
						castShapes[countInJob] = entityStore.castShapes[slot] or defaultShape
						castSizes[countInJob] = entityStore.castSizes[slot] or defaultSize
						ignoreTargets[countInJob] = buffer.readu32(lastHitBuf, off4)
						hasDynamicList[countInJob] = bit32.band(pFlags, Types.FlagBits.DYNAMIC_WORLD) ~= 0
						baseXs[countInJob] = x0
						baseYs[countInJob] = y0
						baseZs[countInJob] = z0
						velXs[countInJob] = vx0
						velYs[countInJob] = vy0
						velZs[countInJob] = vz0
						drags[countInJob] = k
						gravXs[countInJob] = gx
						gravYs[countInJob] = gy
						gravZs[countInJob] = gz
						tBases[countInJob] = startTime
					end
				end
			end

			if countInJob > 0 then
				jobs[#jobs + 1] = {
					batchId = nextBatchId,
					tickId = currentTick,
					dt = stepDt,
					now = tCurr,
					pierceCap = pCap,
					ricochetCap = rCap,
					reentryEpsilon = reEps,
					slots = slots,
					gens = gens,
					startXs = startXs,
					startYs = startYs,
					startZs = startZs,
					endXs = endXs,
					endYs = endYs,
					endZs = endZs,
					tStarts = tStarts,
					tEnds = tEnds,
					flagsList = flagsList,
					projRadii = projRadii,
					castShapes = castShapes,
					castSizes = castSizes,
					ignoreTargets = ignoreTargets,
					hasDynamicList = hasDynamicList,
					baseXs = baseXs,
					baseYs = baseYs,
					baseZs = baseZs,
					velXs = velXs,
					velYs = velYs,
					velZs = velZs,
					drags = drags,
					gravXs = gravXs,
					gravYs = gravYs,
					gravZs = gravZs,
					tBases = tBases,
					hitboxCellSize = hbCellSize,
					worldCellSize = wgCellSize,
					hitboxRecords = hbRecords,
					staticBoxes = staticBoxes,
				}
			end

			cursor = limit
		end

		return jobs
	end

	local function expireDue(entityStore: EntityStoreModule.EntityStore, cutoff: number, onExpire: LifecycleCallback?): ()
		local denseBuf = entityStore.denseActive
		local tEndBuf = entityStore.tEnd
		local genBuf = entityStore.gen
		local d = 0
		while d < entityStore.activeCount do
			local slot = buffer.readu32(denseBuf, d * 4)
			local slotGen = buffer.readu32(genBuf, slot * 4)
			local endTime = buffer.readf64(tEndBuf, slot * 8)
			if cutoff >= endTime then
				if entityStore.free(slot, slotGen) then
					invokeLifecycle(onExpire, slot, slotGen)
				end
			else
				d += 1
			end
		end
	end

	local function stepWithActors(
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		dt: number,
		onHit: HitCallback?,
		onExpire: LifecycleCallback?,
		raycastFn: SweptCollisionModule.RaycastHook?,
		onTerminate: LifecycleCallback?,
		chunkSize: number?,
		raycastFilter: { Instance }?
	): number
		local stepDt = if dt > 0 then dt else 0
		if activeBarrier ~= nil then
			pendingCarryDt += stepDt
			return 0
		end
		stepDt += pendingCarryDt
		pendingCarryDt = 0
		local pool = self.pool
		if pool ~= nil then
			if pool.busy then
				pool.carryDt += stepDt
				return 0
			end
			stepDt += pool.carryDt
			pool.carryDt = 0
			if raycastFn ~= nil or not pool.shouldRun(entityStore.activeCount) then
				return self.stepSerial(
					entityStore,
					hitboxGrid,
					worldGrid,
					collision,
					stepDt,
					onHit,
					onExpire,
					raycastFn,
					onTerminate
				)
			end
		end
		local tCurr = advanceClock(stepDt)
		hitboxGrid.beginTick(self.tickId, stepDt)

		expireDue(entityStore, tCurr - stepDt, onExpire)

		if stepDt <= 0 or entityStore.activeCount <= 0 then
			return 0
		end

		if pool ~= nil then
			local ran = pool.run(self, entityStore, hitboxGrid, worldGrid, collision, stepDt, onHit, onExpire, onTerminate)
			expireDue(entityStore, tCurr, onExpire)
			return ran
		end

		local effectiveChunk = if chunkSize ~= nil and chunkSize > 0 then chunkSize else self.actorChunkSize
		local canDispatch = dispatchHandler ~= nil and #self.actors > 0
		local jobs = buildWorkerJobs(
			entityStore,
			stepDt,
			effectiveChunk,
			if canDispatch then hitboxGrid else nil,
			if canDispatch then worldGrid else nil
		)
		if #jobs == 0 then
			expireDue(entityStore, tCurr, onExpire)
			return 0
		end

		local completedBatchIds: { [number]: boolean } = {}
		local results: { [number]: { SlotStepOutput } } = {}
		local jobIds: { [number]: boolean } = {}
		for j = 1, #jobs do
			jobIds[jobs[j].batchId] = true
		end
		local barrier: ActiveBarrier = {
			tickId = self.tickId,
			remaining = #jobs,
			completedBatchIds = completedBatchIds,
			results = results,
			jobIds = jobIds,
			entityStore = entityStore,
			onHit = onHit,
			onExpire = onExpire,
			onTerminate = onTerminate,
			event = pooledBarrierEvent,
		}
		activeBarrier = barrier

		local processed = 0
		local ok, err = xpcall(function()
			local actorCount = #self.actors
			local handler = dispatchHandler
			local fallbackJobs: { WorkerBatchJob } = {}
			local seeded: { [Actor]: boolean } = {}

			for j = 1, #jobs do
				local job = jobs[j]
				processed += #job.slots
				local dispatched = false
				if handler ~= nil and actorCount > 0 then
					local targetActor = self.actors[((j - 1) % actorCount) + 1]
					if seeded[targetActor] then
						job.hitboxRecords = nil
						job.staticBoxes = nil
					end
					dispatched = handler(targetActor, {
						job = job,
						maxChordLength = self.maxChordLength,
						sagittaEpsilon = self.sagittaEpsilon,
						maxSplits = self.maxSplits,
						raycastFilter = raycastFilter,
					})
					if dispatched then
						seeded[targetActor] = true
					end
				end

				if not dispatched then
					fallbackJobs[#fallbackJobs + 1] = job
				end
			end

			for f = 1, #fallbackJobs do
				local fbJob = fallbackJobs[f]
				if not completedBatchIds[fbJob.batchId] then
					completedBatchIds[fbJob.batchId] = true
					results[fbJob.batchId] = evaluateWorkerJob(fbJob, hitboxGrid, worldGrid, collision, raycastFn)
					barrier.remaining = math.max(0, barrier.remaining - 1)
				end
			end

			local waitStart = os.clock()
			local MAX_BARRIER_WAIT_SEC = 0.25
			while barrier.remaining > 0 do
				if (os.clock() - waitStart) >= MAX_BARRIER_WAIT_SEC then
					for j = 1, #jobs do
						local remJob = jobs[j]
						if not completedBatchIds[remJob.batchId] then
							completedBatchIds[remJob.batchId] = true
							results[remJob.batchId] = evaluateWorkerJob(remJob, hitboxGrid, worldGrid, collision, raycastFn)
						end
					end
					barrier.remaining = 0
					break
				end
				task.delay(MAX_BARRIER_WAIT_SEC - (os.clock() - waitStart), function()
					pooledBarrierEvent:Fire()
				end)
				pooledBarrierEvent.Event:Wait()
			end

			for j = 1, #jobs do
				local batchResults = results[jobs[j].batchId]
				if batchResults ~= nil then
					applyWorkerResults(entityStore, batchResults, onHit, onExpire, onTerminate)
				end
			end
			expireDue(entityStore, tCurr, onExpire)
		end, debug.traceback)

		activeBarrier = nil
		if not ok then
			error(err, 0)
		end

		return processed
	end

	local function stepSerial(
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		dt: number,
		onHit: HitCallback?,
		onExpire: LifecycleCallback?,
		raycastFn: SweptCollisionModule.RaycastHook?,
		onTerminate: LifecycleCallback?
	): number
		local stepDt = if dt > 0 then dt else 0
		local tCurr = advanceClock(stepDt)
		local tPrev = tCurr - stepDt
		hitboxGrid.beginTick(self.tickId, stepDt)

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

		local maxChord = self.maxChordLength
		local sagEps = self.sagittaEpsilon
		local capSplits = self.maxSplits
		local pCap = self.pierceCap
		local rCap = self.ricochetCap
		local reEps = self.reentryEpsilon
		local defaultRad = self.defaultProjRadius
		local defaultShape: SweptCollisionModule.CastShape = self.defaultCastShape
		local defaultSize = self.defaultCastSize
		local dbg: DebugSink? = getDebug()

		local loopCfg = loopScratch.cfg
		local curSlot = 0
		local curGen = 0
		local curOff4 = 0
		local curOff8 = 0
		local curInitStart = 0
		local curK = 0
		local curGx = 0
		local curGy = 0
		local curGz = 0
		local unconsumedHit = false

		local handleSubstepHit: SubstepHitFn = function(
			hc: Types.HitCandidate,
			consumedRicochet: boolean,
			consumedPiercing: boolean,
			nextIgnoreId: number
		): boolean
			if nextIgnoreId ~= 0 then
				buffer.writeu32(lastHitBuf, curOff4, nextIgnoreId)
			end
			if dbg ~= nil and dbg.getVerbosity() ~= "Off" then
				local reason = if consumedRicochet
					then "ricochet"
					elseif consumedPiercing then "pierce"
					else "impact"
				dbg.logHit(curSlot, tostring(hc.targetId), reason, tostring(hc.hitKind), "stepSerial", false)
			end
			invokeHit(onHit, curSlot, curGen, hc)
			if not entityStore.isAlive(curSlot, curGen) or buffer.readf64(tEndBuf, curOff8) == -math.huge then
				unconsumedHit = false
				return true
			end
			unconsumedHit = not consumedPiercing and not consumedRicochet
			return false
		end

		local handleSubstepBounds: SubstepBoundsFn? = if dbg ~= nil and dbg.getVerbosity() ~= "Off"
			then function(subA: number, subB: number, subPtA: vector, subPtB: vector): ()
				local sink = getDebug()
				if sink ~= nil then
					local dtA = math.max(0, subA - curInitStart)
					local dtB = math.max(0, subB - curInitStart)
					local pA = ClosedFormLTI.evalPos(
						buffer.readf64(pos0XBuf, curOff8),
						buffer.readf64(pos0YBuf, curOff8),
						buffer.readf64(pos0ZBuf, curOff8),
						buffer.readf64(vel0XBuf, curOff8),
						buffer.readf64(vel0YBuf, curOff8),
						buffer.readf64(vel0ZBuf, curOff8),
						curGx,
						curGy,
						curGz,
						curK,
						dtA
					)
					local pB = ClosedFormLTI.evalPos(
						buffer.readf64(pos0XBuf, curOff8),
						buffer.readf64(pos0YBuf, curOff8),
						buffer.readf64(pos0ZBuf, curOff8),
						buffer.readf64(vel0XBuf, curOff8),
						buffer.readf64(vel0YBuf, curOff8),
						buffer.readf64(vel0ZBuf, curOff8),
						curGx,
						curGy,
						curGz,
						curK,
						dtB
					)
					local anaA = vector.create(pA.x, pA.y, pA.z)
					local anaB = vector.create(pB.x, pB.y, pB.z)
					sink.drawTrajectory(subPtA, subPtB, anaA, anaB)
				end
			end
			else nil

		local processed = 0
		local d = 0
		while d < entityStore.activeCount do
			local slot = buffer.readu32(denseBuf, d * 4)
			local off8 = slot * 8
			local off4 = slot * 4
			local off2 = slot * 2

			local slotGen = buffer.readu32(genBuf, off4)
			local startTime = buffer.readf64(t0Buf, off8)
			local endTime = buffer.readf64(tEndBuf, off8)

			local spanTStart = math.max(tPrev, startTime)
			local spanTEnd = math.min(tCurr, endTime)

			if stepDt > 0 and spanTEnd > spanTStart then
				processed += 1
				local x0 = buffer.readf64(pos0XBuf, off8)
				local y0 = buffer.readf64(pos0YBuf, off8)
				local z0 = buffer.readf64(pos0ZBuf, off8)
				local vx0 = buffer.readf64(vel0XBuf, off8)
				local vy0 = buffer.readf64(vel0YBuf, off8)
				local vz0 = buffer.readf64(vel0ZBuf, off8)
				local k = buffer.readf32(dragBuf, off4)
				local gx = buffer.readf32(gravXBuf, off4)
				local gy = buffer.readf32(gravYBuf, off4)
				local gz = buffer.readf32(gravZBuf, off4)
				local pFlags = buffer.readu16(flagsBuf, off2)

				local initStartTime = startTime
				local hasDynamic = bit32.band(pFlags, Types.FlagBits.DYNAMIC_WORLD) ~= 0
				unconsumedHit = false
				curSlot = slot
				curGen = slotGen
				curOff4 = off4
				curOff8 = off8
				curInitStart = initStartTime
				curK = k
				curGx = gx
				curGy = gy
				curGz = gz

				loopCfg.collision = collision
				loopCfg.hitboxGrid = hitboxGrid
				loopCfg.worldGrid = worldGrid
				loopCfg.raycastFn = raycastFn
				loopCfg.stepDt = stepDt
				loopCfg.pFlags = pFlags
				loopCfg.projRad = defaultRad
				loopCfg.castShape = entityStore.castShapes[slot] or defaultShape
				loopCfg.castSize = entityStore.castSizes[slot] or defaultSize
				loopCfg.hasDynamic = hasDynamic
				loopCfg.maxChord = maxChord
				loopCfg.sagEps = sagEps
				loopCfg.capSplits = capSplits
				loopCfg.pCap = pCap
				loopCfg.rCap = rCap
				loopCfg.reEps = reEps
				loopCfg.x0 = x0
				loopCfg.y0 = y0
				loopCfg.z0 = z0
				loopCfg.vx0 = vx0
				loopCfg.vy0 = vy0
				loopCfg.vz0 = vz0
				loopCfg.gx = gx
				loopCfg.gy = gy
				loopCfg.gz = gz
				loopCfg.k = k
				loopCfg.startTime = startTime
				loopCfg.spanTStart = spanTStart
				loopCfg.spanTEnd = spanTEnd
				loopCfg.curX = x0
				loopCfg.curY = y0
				loopCfg.curZ = z0
				loopCfg.ignoreId = buffer.readu32(lastHitBuf, off4)
				loopCfg.collectHits = false
				loopCfg.onSubstepHit = handleSubstepHit
				loopCfg.onSubstepBounds = handleSubstepBounds

				local res = runSpanSubstepLoop(loopCfg, loopScratch)

				local terminated = res.terminated
				if res.trapped and not terminated then
					if entityStore.free(slot, slotGen) then
						invokeLifecycle(onExpire, slot, slotGen)
					end
					terminated = true
				elseif unconsumedHit or terminated then
					if entityStore.free(slot, slotGen) then
						invokeLifecycle(onTerminate, slot, slotGen)
					end
					terminated = true
				end

				if not terminated and res.rebased and res.startTime ~= initStartTime and entityStore.isAlive(slot, slotGen) then
					buffer.writef64(pos0XBuf, off8, res.x0)
					buffer.writef64(pos0YBuf, off8, res.y0)
					buffer.writef64(pos0ZBuf, off8, res.z0)
					buffer.writef64(vel0XBuf, off8, res.vx0)
					buffer.writef64(vel0YBuf, off8, res.vy0)
					buffer.writef64(vel0ZBuf, off8, res.vz0)
					buffer.writef64(t0Buf, off8, res.startTime)
				end

				if not terminated and tCurr >= endTime then
					if entityStore.free(slot, slotGen) then
						invokeLifecycle(onExpire, slot, slotGen)
					end
					terminated = true
				end

				if not terminated then
					d += 1
				end
			elseif tCurr >= endTime then
				if entityStore.free(slot, slotGen) then
					invokeLifecycle(onExpire, slot, slotGen)
				end
			else
				d += 1
			end
		end

		return processed
	end

	self.setClock = setClock
	self.advanceClock = advanceClock
	self.registerActor = registerActor
	self.clearActors = clearActors
	self.setDispatchHandler = setDispatchHandler
	self.completeWorkerBatch = completeWorkerBatch
	self.reconstructGrids = reconstructGrids
	self.evaluateWorkerJob = evaluateWorkerJob
	self.buildWorkerJobs = buildWorkerJobs
	self.applyWorkerResults = applyWorkerResults
	self.stepWithActors = stepWithActors
	self.stepSerial = stepSerial

	return self
end

return StepperModule