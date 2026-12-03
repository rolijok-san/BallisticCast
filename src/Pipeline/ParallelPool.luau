--!strict
--[[
 crimoFD 2026 presents...

    ParallelPool: serial-phase orchestrator of the Actor pipeline (pack, dispatch, barrier, ordered apply)

    Usage (server):
      local pool = ParallelPool.attach(engine.scheduler, { template = ServerStorage.BallisticCastWorker, count = 4 })
      engine.step(dt, onHit, onExpire)         routes through the pool whenever it is attached and no custom raycastFn is given
      controller.stepOnce(dt)                  same, because attach registers the Actors and raises useActors
      pool.destroy()                           detaches, disconnects and destroys the Actors

    The template is a Script (RunContext Server or Legacy) whose body is
      require(ReplicatedStorage.BallisticCast.Pipeline.ParallelWorker).start(script:GetActor(), script.Parent.Reply)
    It is cloned into one Actor per worker; each Actor also receives a Reply BindableEvent.

    Per tick (stepWithActors hands over after expiry sweeping):
1. Header and hitbox snapshot are packed once and shared by every message.
2. The dense active range is cut into contiguous chunks of at least minPerActor, at most one chunk per Actor, and
         each chunk is packed straight from EntityStore buffers into an exact-size job buffer (no intermediate tables).
3. Static cells and exclusion filter ride along only for Actors whose last received WorldGrid.version is stale.
4. The stepping coroutine parks until every reply has arrived or timeoutSec elapses. While parked, `busy` is
         raised and any re-entrant step only accumulates its dt in `carryDt`, which the next real step adds, so no span
         of time escapes collision coverage.
5. Replies are applied strictly in batch order. A batch that was never sent, or never answered, is decoded from the
         same job buffer and evaluated on the main VM against the live grids, then applied in its place. Late replies for
         a finished tick are discarded by tickId.

    Below the gate, or whenever a custom raycastFn is supplied, the step stays fully serial: the fixed round trip (about 0.3 ms
    ping floor plus pack and unpack) would otherwise exceed the work saved.
    Adaptive gate (default): pool.minCount starts at 2500 and is re-derived from EMAs of the measured fixed cost, pack cost and
    worker evaluate cost per projectile (see adapt). One parallel probe tick per PROBE_INTERVAL_SEC keeps a too-high gate from
    sticking shut.
    Pinned gate: passing actorThreshold turns adaptation off. The pool engages at actorThreshold and disengages below
    actorThresholdOff (default 80% of it).

    shardByCost (default false): chunk boundaries are cut so every Actor receives about the same estimated work instead of the
    same count. A projectile weighs its estimated substep count for the span: the maximum of the chord split (speed * dt over
    maxChordLength) and the sagitta split (CurvatureBound over the projectile's own gravity, drag and speed), clamped to
    [1, maxSplits] -- the same split estimate the Stepper opens the span with, so the weight tracks the number of evaluateSpan
    calls a projectile will need. It costs one extra pass over the dense range per tick, so turn it on only when fast and slow
    projectiles are mixed and a benchmark shows imbalance. Chunks stay contiguous dense ranges and are applied in batch
    order, so the results are identical to the uniform split.

    trackStats (default false): fills pool.lastStats after every parallel tick with the per-Actor estimated cost, projectile
    count and reply latency of the finished run, plus derived imbalance ratios (max/mean cost, reply spread). It computes the
    per-projectile weights even when shardByCost is off, so uniform and cost sharding can be compared in a benchmark; leave
    it off in production to skip the extra pass.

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

local Codec = require(script.Parent.ParallelCodec)
local StepperModule = require(script.Parent.Stepper)
local EntityStoreModule = require(script.Parent.Parent.Core.EntityStore)
local HitboxGridModule = require(script.Parent.Parent.Core.HitboxGrid)
local WorldGridModule = require(script.Parent.Parent.Core.WorldGrid)
local SweptCollisionModule = require(script.Parent.SweptCollision)
local PierceTable = require(script.Parent.Parent.Core.PierceTable)
local CurvatureBound = require(script.Parent.Parent.Math.CurvatureBound)

export type PoolConfig = {
	template: LuaSourceContainer,
	count: number?,
	parent: Instance?,
	actorThreshold: number?,
	actorThresholdOff: number?,
	minPerActor: number?,
	timeoutSec: number?,
	shardByCost: boolean?,
	trackStats: boolean?,
}

export type ParallelPool = {
	busy: boolean,
	carryDt: number,
	lastStats: RunStats?,
	minCount: number,
	shouldRun: (count: number) -> boolean,
	actors: { Actor },
	run: (
		stepper: StepperModule.Stepper,
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		stepDt: number,
		onHit: ((slot: number, gen: number, hit: any) -> ())?,
		onExpire: ((slot: number, gen: number) -> ())?,
		onTerminate: ((slot: number, gen: number) -> ())?
	) -> number,
	destroy: () -> (),
}

export type ActorRunStat = {
	jobs: number,
	projectiles: number,
	cost: number,
	maxReplyMs: number?,
}

export type RunStats = {
	tickId: number,
	actorCount: number,
	totalProjectiles: number,
	totalCost: number,
	costImbalance: number,
	replySpreadMs: number?,
	perActor: { ActorRunStat },
}

type Job = {
	buf: buffer,
	n: number,
	sent: boolean,
	done: boolean,
	res: buffer?,
	actorIdx: number,
	cost: number,
	replyMs: number?,
}

type Run = {
	tickId: number,
	jobs: { Job },
	remaining: number,
	waiter: thread?,
	startClock: number,
	items: number,
	computeSum: number,
}

-- Damping, not performance guesses: the margin biases the gate toward serial, the deadband stops
-- minCount jittering on EMA noise, the warm-up lets ema()'s min-filter settle before the gate moves.
-- The probe interval only bounds how long a wrongly raised gate stays shut.
local GATE_MARGIN = 1.15
local GATE_DEADBAND = 0.15
local WARMUP_SAMPLES = 8
local PROBE_INTERVAL_SEC = 10

local ParallelPoolModule = {}

function ParallelPoolModule.attach(stepper: StepperModule.Stepper, cfg: PoolConfig): ParallelPool
	local actorCount = if cfg.count ~= nil and cfg.count >= 1 then math.floor(cfg.count) else 4
	local minPerActor = if cfg.minPerActor ~= nil and cfg.minPerActor >= 1 then math.floor(cfg.minPerActor) else 32
	local timeoutSec = if cfg.timeoutSec ~= nil and cfg.timeoutSec > 0 then cfg.timeoutSec else 0.25
	local parent = cfg.parent or workspace
	local shardByCost = cfg.shardByCost == true
	local trackStats = cfg.trackStats == true

	local container = Instance.new("Folder")
	container.Name = "BallisticCastActors"

	local actors: { Actor } = {}
	local connections: { RBXScriptConnection } = {}
	local sentVersion: { [Actor]: number } = {}
	local sentPierce: { [Actor]: PierceTable.Snapshot } = {}
	local pierceCurrent: PierceTable.Snapshot = PierceTable.snapshot()
	local itemPool: { StepperModule.SlotStepOutput } = {}
	local fallbackScratch = Codec.newJobScratch()
	local cum: { number } = {}
	local current: Run? = nil

	-- Measured cost model (EMAs of seconds). fixed: per-tick main-thread cost independent of n.
	-- packPer: main-thread pack cost per projectile. computePer: worker evaluate time per projectile
	-- (the serial-path cost).
	local fixed, packPer, computePer = 0, 0, 0
	local samples = 0

	local function onReply(batchId: number, tickId: number, payload: buffer, computeSec: number?): ()
		local run = current
		if run == nil or run.tickId ~= tickId then
			return
		end
		local job = run.jobs[batchId]
		if job == nil or job.done or job.res ~= nil then
			return
		end
		job.res = payload
		job.replyMs = (os.clock() - run.startClock) * 1000
		if computeSec ~= nil then
			run.items += job.n
			run.computeSum += computeSec
		end
		run.remaining -= 1
		if run.remaining <= 0 then
			local waiter = run.waiter
			if waiter ~= nil then
				run.waiter = nil
				task.spawn(waiter)
			end
		end
	end

	local pool: ParallelPool

	-- First 4 samples keep the minimum (cold caches and JIT inflate them); after that an
	-- EMA whose sample is capped at 3x the average, so one GC spike moves it at most 20%.
	local function ema(old: number, x: number): number
		if old == 0 then
			return x
		end
		if samples <= 4 then
			return math.min(old, x)
		end
		return old + (math.min(x, old * 3) - old) * 0.1
	end

	-- Fed by every fully answered parallel tick; no tuned thresholds.
	--   parallel main-thread cost = fixed + (packPer + apply) * n
	--   serial   main-thread cost = (computePer + apply) * n   (workers run the same code)
	-- Apply cancels, so parallel wins above n = fixed / (computePer - packPer); keep GATE_MARGIN.
	local function adapt(items: number, fixedT: number, packT: number, computeSum: number): ()
		samples += 1
		fixed = ema(fixed, fixedT)
		packPer = ema(packPer, packT / items)
		computePer = ema(computePer, computeSum / items)
		if samples < WARMUP_SAMPLES then
			return
		end
		local gain = computePer - packPer
		local gate = if gain > 0 then math.clamp(math.ceil(GATE_MARGIN * fixed / gain), 32, 8192) else 8192
		if math.abs(gate - pool.minCount) > GATE_DEADBAND * pool.minCount then
			pool.minCount = gate
		end
	end

	-- Serial ticks produce no samples, so let one through as a parallel probe every
	-- PROBE_INTERVAL_SEC of wall time (frame-rate independent, unlike a tick count); otherwise a
	-- gate raised by a bad estimate could never reopen. 32 = the gate's lower clamp.
	local lastProbe = os.clock()
	local function probe(count: number): boolean
		local now = os.clock()
		if now - lastProbe < PROBE_INTERVAL_SEC or count < 32 then
			return false
		end
		lastProbe = now
		return true
	end

	local function run(
		stepperRef: StepperModule.Stepper,
		entityStore: EntityStoreModule.EntityStore,
		hitboxGrid: HitboxGridModule.HitboxGrid,
		worldGrid: WorldGridModule.WorldGrid,
		collision: SweptCollisionModule.SweptCollision,
		stepDt: number,
		onHit: ((slot: number, gen: number, hit: any) -> ())?,
		onExpire: ((slot: number, gen: number) -> ())?,
		onTerminate: ((slot: number, gen: number) -> ())?
	): number
		local count = entityStore.activeCount
		local liveActors = #actors
		if count <= 0 or liveActors <= 0 or stepDt <= 0 then
			return 0
		end
		local c0 = os.clock()
		local tCurr = stepperRef.now
		local tPrev = tCurr - stepDt
		local tickId = stepperRef.tickId

		local hdr = Codec.packHeader(
			tickId,
			stepDt,
			tCurr,
			stepperRef.pierceCap,
			stepperRef.ricochetCap,
			stepperRef.reentryEpsilon,
			stepperRef.defaultProjRadius,
			stepperRef.maxChordLength,
			stepperRef.sagittaEpsilon,
			stepperRef.maxSplits,
			hitboxGrid.cellSize,
			worldGrid.cellSize,
			stepDt,
			stepperRef.defaultCastShape,
			stepperRef.defaultCastSize
		)
		local hbBuf, hbCount = Codec.packHitboxes(hitboxGrid)
		local version = worldGrid.version
		local pierceSnap = PierceTable.snapshot()
		local pierceChanged = not PierceTable.equal(pierceSnap, pierceCurrent)
		if pierceChanged then
			pierceCurrent = pierceSnap
		end
		local cA = os.clock()
		local packT, sendT = 0, 0
		local staticBuf: buffer? = nil
		local filter: { Instance }? = nil

		local chunk = math.max(minPerActor, math.ceil(count / liveActors))
		local nParts = 0
		local total = 0
		local computeWeights = shardByCost or trackStats
		if computeWeights then
			local tw = os.clock()
			table.clear(cum)
			if shardByCost then
				nParts = math.max(1, math.min(liveActors, count // minPerActor))
			end
			local denseBuf = entityStore.denseActive
			local velXBuf = entityStore.vel0X
			local velYBuf = entityStore.vel0Y
			local velZBuf = entityStore.vel0Z
			local gravXBuf = entityStore.gravX
			local gravYBuf = entityStore.gravY
			local gravZBuf = entityStore.gravZ
			local dragBuf = entityStore.drag
			local capSplits = math.max(1, stepperRef.maxSplits)
			local chordInv = if stepperRef.maxChordLength > 0 then stepDt / stepperRef.maxChordLength else 0
			local sagEps = stepperRef.sagittaEpsilon
			local sagThresh = sagEps * sagEps * 32
			local dt2 = stepDt * stepDt
			for d = 0, count - 1 do
				local slot = buffer.readu32(denseBuf, d * 4)
				local off8 = slot * 8
				local off4 = slot * 4
				local vx = buffer.readf64(velXBuf, off8)
				local vy = buffer.readf64(velYBuf, off8)
				local vz = buffer.readf64(velZBuf, off8)
				local vSq = vx * vx + vy * vy + vz * vz
				local speed = math.sqrt(vSq)
				local gx = buffer.readf32(gravXBuf, off4)
				local gy = buffer.readf32(gravYBuf, off4)
				local gz = buffer.readf32(gravZBuf, off4)
				local k = buffer.readf32(dragBuf, off4)
				local w = if chordInv > 0 then math.ceil(speed * chordInv) else 1
				local gSq = gx * gx + gy * gy + gz * gz
				if (gSq + k * k * vSq) * dt2 * dt2 > sagThresh then
					local sSplits = CurvatureBound.computeSplits(math.sqrt(gSq) + math.abs(k) * speed, stepDt, sagEps, capSplits)
					if sSplits > w then
						w = sSplits
					end
				end
				if w < 1 then
					w = 1
				elseif w > capSplits then
					w = capSplits
				end
				total += w
				cum[d + 1] = total
			end
			packT += os.clock() - tw
		end
		local jobs: { Job } = {}
		local processed = 0
		local sentCount = 0
		local from = 0
		local part = 0
		while from < count do
			local to = math.min(count, from + chunk)
			if shardByCost then
				part += 1
				if part >= nParts then
					to = count
				else
					to = from + 1
					local goal = total * part / nParts
					while to < count and cum[to] < goal do
						to += 1
					end
				end
			end
			local rangeFrom = from
			local tp = os.clock()
			local jobBuf, n = Codec.packJobs(
				entityStore,
				from,
				to,
				tPrev,
				tCurr,
				stepperRef.defaultCastShape,
				stepperRef.defaultCastSize,
				stepperRef.defaultProjRadius
			)
			packT += os.clock() - tp
			from = to
			if jobBuf ~= nil and n > 0 then
				local id = #jobs + 1
				local actorIdx = ((id - 1) % liveActors) + 1
				local actor = actors[actorIdx]
				local jobCost = if computeWeights
					then cum[to] - (if rangeFrom > 0 then cum[rangeFrom] else 0)
					else n
				local attachStatic = sentVersion[actor] ~= version
				local attachPierce = pierceChanged or sentPierce[actor] == nil
				if attachStatic and staticBuf == nil then
					staticBuf = Codec.packStatic(worldGrid)
					filter = worldGrid.getDynamicExclude()
				end
				local ts = os.clock()
				local ok = pcall(
					actor.SendMessage,
					actor,
					"step",
					id,
					tickId,
					jobBuf,
					n,
					hbBuf,
					hbCount,
					hdr,
					version,
					if attachStatic then staticBuf else false,
					if attachStatic then filter else false,
					if attachPierce then pierceCurrent else false
				)
				sendT += os.clock() - ts
				if ok then
					sentCount += 1
					if attachStatic then
						sentVersion[actor] = version
					end
					if attachPierce then
						sentPierce[actor] = pierceCurrent
					end
				end
				jobs[id] = {
					buf = jobBuf,
					n = n,
					sent = ok,
					done = false,
					res = nil,
					actorIdx = actorIdx,
					cost = jobCost,
					replyMs = nil,
				}
				processed += n
			end
		end

		local rItems, rCompute = 0, 0
		if sentCount > 0 then
			local state: Run = {
				tickId = tickId,
				jobs = jobs,
				remaining = sentCount,
				waiter = coroutine.running(),
				startClock = os.clock(),
				items = 0,
				computeSum = 0,
			}
			current = state
			pool.busy = true
			local timer = task.delay(timeoutSec, function()
				local waiter = state.waiter
				if waiter ~= nil then
					state.waiter = nil
					if coroutine.status(waiter) == "suspended" then
						task.spawn(waiter)
					end
				end
			end)
			coroutine.yield()
			state.waiter = nil
			pcall(task.cancel, timer)
			pool.busy = false
			current = nil
			rItems, rCompute = state.items, state.computeSum
		end

		if trackStats then
			local perActor: { ActorRunStat } = {}
			for a = 1, liveActors do
				perActor[a] = { jobs = 0, projectiles = 0, cost = 0, maxReplyMs = nil }
			end
			for id = 1, #jobs do
				local job = jobs[id]
				local stat = perActor[job.actorIdx]
				stat.jobs += 1
				stat.projectiles += job.n
				stat.cost += job.cost
				local replyMs = job.replyMs
				if replyMs ~= nil and (stat.maxReplyMs == nil or replyMs > stat.maxReplyMs) then
					stat.maxReplyMs = replyMs
				end
			end
			local actorsWithJobs = 0
			local totalProjectiles = 0
			local totalCost = 0
			for a = 1, liveActors do
				if perActor[a].jobs > 0 then
					actorsWithJobs += 1
					totalProjectiles += perActor[a].projectiles
					totalCost += perActor[a].cost
				end
			end
			local costImbalance = 0
			local replySpreadMs: number? = nil
			if actorsWithJobs > 0 then
				local meanCost = totalCost / actorsWithJobs
				if meanCost > 0 then
					local maxCost = 0
					for a = 1, liveActors do
						if perActor[a].cost > maxCost then
							maxCost = perActor[a].cost
						end
					end
					costImbalance = maxCost / meanCost
				end
				local minReply: number? = nil
				local maxReply: number? = nil
				for a = 1, liveActors do
					local r = perActor[a].maxReplyMs
					if r ~= nil then
						if minReply == nil or r < minReply then
							minReply = r
						end
						if maxReply == nil or r > maxReply then
							maxReply = r
						end
					end
				end
				if minReply ~= nil and maxReply ~= nil then
					replySpreadMs = maxReply - minReply
				end
			end
			pool.lastStats = {
				tickId = tickId,
				actorCount = liveActors,
				totalProjectiles = totalProjectiles,
				totalCost = totalCost,
				costImbalance = costImbalance,
				replySpreadMs = replySpreadMs,
				perActor = perActor,
			}
		end

		for id = 1, #jobs do
			local job = jobs[id]
			job.done = true
			local payload = job.res
			local results: { any }? = nil
			if payload ~= nil then
				table.clear(itemPool)
				results = Codec.unpackResults(payload, itemPool)
			end
			if results ~= nil then
				stepperRef.applyWorkerResults(entityStore, results, onHit, onExpire, onTerminate)
			else
				local decoded = Codec.decodeJob(fallbackScratch, job.buf, job.n, hdr)
				local outputs = stepperRef.evaluateWorkerJob(decoded, hitboxGrid, worldGrid, collision, nil)
				stepperRef.applyWorkerResults(entityStore, outputs, onHit, onExpire, onTerminate)
			end
		end

		-- Learn only from ticks where every worker answered (timeouts run a fallback on main).
		if sentCount > 0 and rItems == processed then
			adapt(processed, (cA - c0) + sendT, packT, rCompute)
		end

		return processed
	end

	local onAt = if cfg.actorThreshold ~= nil and cfg.actorThreshold >= 0 then cfg.actorThreshold else 2500
	local offAt = if cfg.actorThresholdOff ~= nil and cfg.actorThresholdOff >= 0
		then math.min(cfg.actorThresholdOff, onAt)
		else math.floor(onAt * 0.8)
	local pinned = cfg.actorThreshold ~= nil and cfg.actorThreshold >= 0
	local parallelOn = false

	local function shouldRun(count: number): boolean
		if not pinned then
			return count >= pool.minCount or probe(count)
		end
		if parallelOn then
			if count < offAt then
				parallelOn = false
			end
		elseif count >= onAt then
			parallelOn = true
		end
		return parallelOn
	end

	pool = {
		busy = false,
		carryDt = 0,
		lastStats = nil :: RunStats?,
		minCount = onAt,
		shouldRun = shouldRun,
		actors = actors,
		run = run,
		destroy = function(): () end,
	}

	for i = 1, actorCount do
		local actor = Instance.new("Actor")
		actor.Name = "W" .. i
		local reply = Instance.new("BindableEvent")
		reply.Name = "Reply"
		reply.Parent = actor
		local worker = cfg.template:Clone()
		worker.Name = "Worker"
		worker.Parent = actor
		actor.Parent = container
		connections[i] = reply.Event:Connect(onReply)
		actors[i] = actor
		stepper.registerActor(actor)
	end
	container.Parent = parent

	stepper.useActors = true
	stepper.pool = pool

	pool.destroy = function(): ()
		if stepper.pool == pool then
			stepper.pool = nil
		end
		for i = 1, #connections do
			connections[i]:Disconnect()
		end
		table.clear(connections)
		stepper.clearActors()
		stepper.useActors = false
		table.clear(actors)
		container:Destroy()
	end

	return pool
end

return ParallelPoolModule