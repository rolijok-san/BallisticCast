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
         (batchId, tickId, buffer). If Fire is refused in the parallel phase the worker synchronizes once and keeps
         that route for the rest of its life.

    No state is shared with the main VM; results are applied serially by ParallelPool in ascending batch order.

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
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local Types = require(script.Parent.Parent.Types)
local HitboxGridModule = require(script.Parent.Parent.Core.HitboxGrid)
local WorldGridModule = require(script.Parent.Parent.Core.WorldGrid)
local Codec = require(script.Parent.ParallelCodec)
local StepperModule = require(script.Parent.Stepper)

local ParallelWorker = {}

function ParallelWorker.start(actor: Actor, reply: BindableEvent): ()
	local staticParams = RaycastParams.new()
	staticParams.FilterType = Enum.RaycastFilterType.Exclude
	local openParams = RaycastParams.new()
	openParams.FilterType = Enum.RaycastFilterType.Exclude

	local function cast(origin: vector, direction: vector, radius: number, filter: { Instance }): RaycastResult?
		local params = if #filter > 0 then staticParams else openParams
		local pos = Vector3.new(origin.x, origin.y, origin.z)
		local dir = Vector3.new(direction.x, direction.y, direction.z)
		if radius > 0 then
			return workspace:Spherecast(pos, radius, dir, params)
		end
		return workspace:Raycast(pos, dir, params)
	end

	local stepper = StepperModule.new({})
	local hitboxGrid = HitboxGridModule.new(16)
	local worldGrid = WorldGridModule.new(32)
	local recordPool: { Types.HitboxRecord } = {}
	local jobScratch = Codec.newJobScratch()
	local fireOk: boolean? = nil

	local function send(batchId: number, tickId: number, payload: buffer): ()
		if fireOk ~= false then
			local ok = pcall(reply.Fire, reply, batchId, tickId, payload)
			if ok then
				fireOk = true
				return
			end
			fireOk = false
		end
		task.synchronize()
		reply:Fire(batchId, tickId, payload)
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
			filter: any
		)
			local sweepDt = Codec.applyHeader(hdr, stepper, hitboxGrid, worldGrid)
			Codec.unpackHitboxes(hbBuf, hbCount, hitboxGrid, recordPool)
			hitboxGrid.beginTick(tickId, sweepDt)

			if typeof(staticBuf) == "buffer" then
				Codec.applyStatic(staticBuf, worldGrid)
				if type(filter) == "table" then
					Codec.applyFilter(filter, worldGrid)
					task.synchronize()
					staticParams.FilterDescendantsInstances = worldGrid.getStaticFilter()
					task.desynchronize()
				end
			end

			local job = Codec.decodeJob(jobScratch, jobBuf, jobCount, hdr)
			local outputs = stepper.evaluateWorkerJob(job, hitboxGrid, worldGrid, nil, cast :: any)
			send(batchId, tickId, Codec.packResults(outputs))
		end
	)
end

return ParallelWorker
