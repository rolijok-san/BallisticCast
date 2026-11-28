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

    Below minParallelCount active projectiles, or whenever a custom raycastFn is supplied, the step stays fully serial:
    the fixed round trip (about 0.3 ms ping floor plus pack and unpack) would otherwise exceed the work saved.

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

export type PoolConfig = {
	template: LuaSourceContainer,
	count: number?,
	parent: Instance?,
	minParallelCount: number?,
	minPerActor: number?,
	timeoutSec: number?,
}

export type ParallelPool = {
	busy: boolean,
	carryDt: number,
	minCount: number,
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

type Job = {
	buf: buffer,
	n: number,
	sent: boolean,
	done: boolean,
	res: buffer?,
}

type Run = {
	tickId: number,
	jobs: { Job },
	remaining: number,
	waiter: thread?,
}

local ParallelPoolModule = {}

function ParallelPoolModule.attach(stepper: StepperModule.Stepper, cfg: PoolConfig): ParallelPool
	local actorCount = if cfg.count ~= nil and cfg.count >= 1 then math.floor(cfg.count) else 4
	local minPerActor = if cfg.minPerActor ~= nil and cfg.minPerActor >= 1 then math.floor(cfg.minPerActor) else 32
	local timeoutSec = if cfg.timeoutSec ~= nil and cfg.timeoutSec > 0 then cfg.timeoutSec else 0.25
	local parent = cfg.parent or workspace

	local container = Instance.new("Folder")
	container.Name = "BallisticCastActors"

	local actors: { Actor } = {}
	local connections: { RBXScriptConnection } = {}
	local sentVersion: { [Actor]: number } = {}
	local itemPool: { StepperModule.SlotStepOutput } = {}
	local fallbackScratch = Codec.newJobScratch()
	local current: Run? = nil

	local function onReply(batchId: number, tickId: number, payload: buffer): ()
		local run = current
		if run == nil or run.tickId ~= tickId then
			return
		end
		local job = run.jobs[batchId]
		if job == nil or job.done or job.res ~= nil then
			return
		end
		job.res = payload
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
		local staticBuf: buffer? = nil
		local filter: { Instance }? = nil

		local chunk = math.max(minPerActor, math.ceil(count / liveActors))
		local jobs: { Job } = {}
		local processed = 0
		local sentCount = 0
		local from = 0
		while from < count do
			local to = math.min(count, from + chunk)
			local jobBuf, n = Codec.packJobs(
				entityStore,
				from,
				to,
				tPrev,
				tCurr,
				stepperRef.defaultCastShape,
				stepperRef.defaultCastSize
			)
			from = to
			if jobBuf ~= nil and n > 0 then
				local id = #jobs + 1
				local actor = actors[((id - 1) % liveActors) + 1]
				local attachStatic = sentVersion[actor] ~= version
				if attachStatic and staticBuf == nil then
					staticBuf = Codec.packStatic(worldGrid)
					filter = worldGrid.getStaticFilter()
				end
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
					if attachStatic then filter else false
				)
				if ok then
					sentCount += 1
					if attachStatic then
						sentVersion[actor] = version
					end
				end
				jobs[id] = { buf = jobBuf, n = n, sent = ok, done = false, res = nil }
				processed += n
			end
		end

		if sentCount > 0 then
			local state: Run = { tickId = tickId, jobs = jobs, remaining = sentCount, waiter = coroutine.running() }
			current = state
			pool.busy = true
			local timer = task.delay(timeoutSec, function()
				local waiter = state.waiter
				if waiter ~= nil then
					state.waiter = nil
					task.spawn(waiter)
				end
			end)
			coroutine.yield()
			pcall(task.cancel, timer)
			pool.busy = false
			current = nil
		end

		for id = 1, #jobs do
			local job = jobs[id]
			job.done = true
			local payload = job.res
			if payload ~= nil then
				stepperRef.applyWorkerResults(entityStore, Codec.unpackResults(payload, itemPool), onHit, onExpire, onTerminate)
			else
				local decoded = Codec.decodeJob(fallbackScratch, job.buf, job.n, hdr)
				local outputs = stepperRef.evaluateWorkerJob(decoded, hitboxGrid, worldGrid, collision, nil)
				stepperRef.applyWorkerResults(entityStore, outputs, onHit, onExpire, onTerminate)
			end
		end

		return processed
	end

	pool = {
		busy = false,
		carryDt = 0,
		minCount = if cfg.minParallelCount ~= nil and cfg.minParallelCount >= 0 then cfg.minParallelCount else 256,
		actors = actors,
		run = run,
		destroy = nil :: any,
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