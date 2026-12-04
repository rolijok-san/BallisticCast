--!strict
--[[
 crimoFD 2026 presents...

   ParallelWorker: Actor-side executor of the hitbox pass and the world pass

    One "step" message per Actor per tick:
      (batchId, tickId, jobBuffer, jobCount, hitboxBuffer, hitboxCount, headerBuffer, worldVersion, staticBuffer|false, filter|false)

    The worker owns a private Stepper, HitboxGrid and WorldGrid. Per message it
1. adopts the header (chord, sagitta and split caps, grid cell sizes),
2. refills the hitbox grid from the snapshot buffer into recycled record tables and calls beginTick with the
         same sweepDt the serial path used, so bucket coverage is identical,
3. replaces the occupied-cell set and the dynamic exclusion filter only when a staticBuffer is attached. Writing
         RaycastParams.FilterDescendantsInstances is forbidden in the parallel phase (engine error "not safe to modify in
         parallel"), so that single write is wrapped in task.synchronize / task.desynchronize and happens once per
         WorldGrid.version change; two RaycastParams objects (static exclusion, open) are then only read by the casts,
4. decodes the job buffer into recycled arrays and runs Stepper.evaluateWorkerJob, which performs the hitbox
         swept tests and the static / dynamic world casts. workspace:Raycast and workspace:Spherecast are legal in the
         parallel phase, so the casts execute off the main thread,
5. packs only events (hits, rebases, expiries) into a result buffer and fires the Reply BindableEvent
         (batchId, tickId, buffer, computeSec). If Fire is refused in the parallel phase the worker synchronizes once and keeps
         that route for the rest of its life.

    No state is shared with the main VM; results are applied serially by ParallelPool in ascending batch order.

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
local HitboxGridModule = require(script.Parent.Parent.Core.HitboxGrid)
local WorldGridModule = require(script.Parent.Parent.Core.WorldGrid)
local Codec = require(script.Parent.ParallelCodec)
local StepperModule = require(script.Parent.Stepper)
local PierceTable = require(script.Parent.Parent.Core.PierceTable)

local ParallelWorker = {}

function ParallelWorker.start(actor: Actor, reply: BindableEvent): ()
	local staticParams = RaycastParams.new()
	staticParams.FilterType = Enum.RaycastFilterType.Exclude
	local openParams = RaycastParams.new()
	openParams.FilterType = Enum.RaycastFilterType.Exclude

	local function cast(
		origin: vector,
		direction: vector,
		filter: { Instance },
		castShape: string?,
		castSize: vector?,
		radius: number?
	): RaycastResult?
		local params = if #filter > 0 then staticParams else openParams
		local pos = Vector3.new(origin.x, origin.y, origin.z)
		local dir = Vector3.new(direction.x, direction.y, direction.z)
		if castShape == "Blockcast" and castSize ~= nil then
			local size = Vector3.new(
				math.max(1e-3, math.abs(castSize.x)),
				math.max(1e-3, math.abs(castSize.y)),
				math.max(1e-3, math.abs(castSize.z))
			)
			local lookAt = if dir.Magnitude > 1e-6 then CFrame.lookAt(pos, pos + dir) else CFrame.new(pos)
			return workspace:Blockcast(lookAt, size, dir, params)
		end
		if castShape == "Spherecast" and radius ~= nil and radius > 0 then
			return workspace:Spherecast(pos, radius, dir, params)
		end
		return workspace:Raycast(pos, dir, params)
	end

	local stepper = StepperModule.new({})
	local hitboxGrid = HitboxGridModule.new(16)
	local worldGrid = WorldGridModule.new(32)
	local recordPool: { Types.HitboxRecord } = {}
	local jobScratch = Codec.newJobScratch()
	local forceSyncSend = false
	local hasStatic = false
	local hasPierce = false

	local function send(batchId: number, tickId: number, payload: buffer, computeSec: number?): ()
		if not forceSyncSend then
			local ok = pcall(reply.Fire, reply, batchId, tickId, payload, computeSec)
			if ok then
				return
			end
			forceSyncSend = true
		end
		task.synchronize()
		reply:Fire(batchId, tickId, payload, computeSec)
		task.desynchronize()
	end

	local function evaluate(
		tickId: number,
		jobBuf: buffer,
		jobCount: number,
		hbBuf: buffer,
		hbCount: number,
		hdr: buffer,
		staticBuf: any,
		filter: any,
		pierce: any
	): (buffer, number)
		local newStatic = typeof(staticBuf) == "buffer"
		local newPierce = type(pierce) == "table"
		if newStatic then
			hasStatic = false
		end
		if newPierce then
			hasPierce = false
		end

		if newPierce then
			PierceTable.apply(pierce)
			hasPierce = true
		end
		if newStatic then
			Codec.applyStatic(staticBuf, worldGrid)
			Codec.applyFilter(filter, worldGrid)
			task.synchronize()
			staticParams.FilterDescendantsInstances = worldGrid.getDynamicExclude()
			task.desynchronize()
			hasStatic = true
		end
		assert(hasStatic and hasPierce, "ParallelWorker: static or pierce data missing")

		local sweepDt = Codec.applyHeader(hdr, stepper, hitboxGrid, worldGrid)
		hitboxGrid.beginTick(tickId, sweepDt)
		Codec.unpackHitboxes(hbBuf, hbCount, hitboxGrid, recordPool)

		local job = Codec.decodeJob(jobScratch, jobBuf, jobCount, hdr)
		local t0 = os.clock()
		local outputs = stepper.evaluateWorkerJob(job, hitboxGrid, worldGrid, nil, cast :: any)
		local computeSec = os.clock() - t0
		return Codec.packResults(outputs), computeSec
	end

	actor:BindToMessageParallel(
		"step",
		function(
			batchId: number,
			tickId: number,
			jobBuf: buffer,
			jobCount: number,
			hbBuf: buffer,
			hbCount: number,
			hdr: buffer,
			_worldVersion: number,
			staticBuf: any,
			filter: any,
			pierce: any
		)
			local ok, result, computeSec =
				pcall(evaluate, tickId, jobBuf, jobCount, hbBuf, hbCount, hdr, staticBuf, filter, pierce)
			if ok then
				send(batchId, tickId, result :: any, computeSec)
				return
			end
			task.desynchronize()
			warn("ParallelWorker: step failed:", result)
			jobScratch = Codec.newJobScratch()
			send(batchId, tickId, buffer.create(0), nil)
		end
	)
end

return ParallelWorker