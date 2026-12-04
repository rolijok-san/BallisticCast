# BallisticCast

My projectile library for Roblox. Bullets with drag and gravity that can pierce, ricochet and break into fragments. Written in strict, native Luau.

## Installation

Drop the `BallisticCast` folder into `ReplicatedStorage` and require `BallisticCast.Caster`. You don't need to set up a loop, it runs its own.

Networking stuff (spawn batches, hit claims, resync) lives on `caster.engine`. If you want Actors, you'll also need a [worker script](#parallel-stepping).

## Quick start

```lua
local BallisticCast = game:GetService("ReplicatedStorage").BallisticCast
local Caster = require(BallisticCast.Caster)

local caster = Caster.new({
	drag = 0.35, -- exponential drag coefficient
	lifetime = 5, -- seconds before a projectile expires
	pierceCap = 4, -- pierce budget per projectile
	ricochetCap = 3,
	useActors = true, -- parallel stepping (see Known Limitations)
	enableRenderer = true, -- pooled part rendering via BulkMoveTo
})

caster.Hit:Connect(function(_caster, handle, hit)
	print("hit:", hit.kind, hit.targetId, hit.position, hit.normal)
end)

caster.Expired:Connect(function(_caster, handle)
	print("expired:", handle)
end)

-- Fire from a position, in a direction, at a speed:
local handle = caster:Fire(muzzlePosition, aimDirection, 350)

-- Later:
local pos = caster:PositionAt(handle)
caster:Despawn(handle)
caster:Destroy()
```

You can override these per shot: `drag`, `lifetime`, `gravity` (Vector3), `startTime`, `flags`, `localId`, `castShape`, `castSize` (Vector3). If `direction` is zero you get nil back.

### Caster API

```lua
caster:IsAlive(handle)    -- still being simulated?
caster:PositionAt(handle) -- Vector3, or nil
caster:Despawn(handle)    -- true if it removed it
caster:SetDebug(level, trajectories, wireStats) -- needs the Debug module, otherwise does nothing
caster:Destroy()          -- stops the loop, clears signals, removes Actors and renderer parts
```

`caster.drag` and `caster.lifetime` are the defaults for new shots. `Hit` and `Expired` both support `Connect` and `Disconnect`.

## Flags

Flags turn on behaviour per shot. Combine them with `bit32.bor`:

```lua
local Types = require(BallisticCast.Types)
local Flags = Types.FlagBits

caster:Fire(origin, direction, 350, { flags = bit32.bor(Flags.VISIBLE, Flags.PIERCING, Flags.RICOCHET) })
```

| Flag | Value | Effect |
|---|---|---|
| PIERCING | 1 | Passes through hits while the pierce budget (`pierceCap`) covers the cost, see Pierce costs |
| RICOCHET | 2 | Bounces while `ricochetCap` allows; when PIERCING is also set and the pierce is affordable, it pierces instead |
| OPT_IN_FIELD | 4 | Reserved, the library does not read it |
| VISIBLE | 8 | Drawn by the renderer |
| DYNAMIC_WORLD | 16 | Also casts against parts registered with `worldGrid.registerDynamicPart` |
| CLIENT_PREDICTED | 32 | Reserved, the library does not read it |
| SPALL | 64 | Fragments on every hit, requires the `spall` config, see Spall |

- If your bullets went invisible: passing `flags` replaces the default, so add VISIBLE back.
- Only VISIBLE and DYNAMIC_WORLD are accepted from the wire (spawn batches and resync).

## Presets

If you don't want to tune everything yourself, start from a preset. Pass it to `Caster.new`, or change a few values with `merge`. Each sets capacity, hitboxCellSize, worldCellSize, useActors, enableRenderer, maxChordLength, sagittaEpsilon, maxSplits, pierceCap, ricochetCap, reentryEpsilon and defaultProjRadius.

| Preset | capacity | useActors | enableRenderer | sagittaEpsilon | maxSplits | pierceCap / ricochetCap | Use when |
|---|---|---|---|---|---|---|---|
| HighFidelity | 10240 | false | true | 0.015 | 16 | 4 / 4 | Smallest curvature error, no Actors |
| Balanced | 10240 | false | true | 0.05 | 8 | 4 / 3 | General purpose, the [Error bound](#error-bound) example |
| HighThroughput | 20480 | true | true | 0.15 | 4 | 2 / 2 | Highest counts: Actors on, coarser sagitta |
| ServerAuthoritative | 10240 | true | false | 0.03 | 12 | 4 / 3 | Dedicated simulation: Actors on, renderer off |

```lua
local Presets = require(BallisticCast.Presets)
local caster = Caster.new(Presets.merge(Presets.HighThroughput, { capacity = 50000 }))
```

`Presets.merge(preset, overrides?)` returns an unfrozen copy with the overrides applied.

## Configuration

The ones you'll probably touch:

| Field | Default | |
|---|---|---|
| drag, lifetime | 0, 5 | Defaults for each shot. `Caster.new` only |
| capacity | | Max projectiles |
| useActors, enableRenderer | false | |
| pierceCap, ricochetCap | | Per projectile |
| maxSplits, sagittaEpsilon, maxChordLength | 8, -, - | Collision precision. More splits or a smaller epsilon is more accurate and slower |
| hitboxCellSize, worldCellSize | | Spatial grid cell sizes |
| defaultProjRadius, reentryEpsilon | | Projectile size, and the nudge off a surface after a bounce |
| defaultCastShape, defaultCastSize | "Spherecast" | Or "Raycast", "Blockcast" |
| spall, renderOptions | | See [Spall](#spall) and below |
| renderContainer, renderTemplate | | Where to draw, and what |

For networking:

```lua
rewindWindowSec = 0.25,     -- how far back hit claims can look
rewindSlack = 0.5,          -- tolerance in studs
maxClaimsPerSec = 60,       -- per player
maxResyncDesyncSec = 0.5,   -- max clock gap on a resync
resyncMinIntervalSec = 0.05,
maxResyncDriftStuds = 5,    maxResyncVelDrift = 50,       -- per resync
maxResyncTotalDriftStuds = 20, maxResyncTotalVelDrift = 200, -- since the first one
```

There's also `initialTime`, plus `debugVerbosity` ("Off", "Errors", "Verbose"), `debugTrajectories`, `debugWireStats`, `perfStats`, `perfTextSize` and `perfTextColor`, which are `Caster.new` only.

### Render options

```lua
renderOptions = {
	tracerMode = "Part",    -- or "Beam"
	cullDistance = 2000,
	cullOffscreen = true,
	frustumPad = 8,         -- margin around the screen, studs
	parkCFrame = CFrame.new(0, 100000, 0), -- where unused parts wait
	bulkMoveChunk = 3000,

	-- far away projectiles update less often
	lodDistance = 250,
	warmDistance = 250,     -- falls back to lodDistance; 0 disables
	coldDistance = nil,     -- default: max(2 * warm, 0.5 * cull), so 1000 here
	warmStride = 2,
	coldStride = 4,
	warmMode = "Step",      -- "Compact" shrinks them and drops trails
	coldMode = "Step",      -- "Cull" hides them (Part mode only)
	warmScale = 0.5,
}
```

### Parallel stepping

`ParallelPool.attach(scheduler, options)` requires `options.template`: a Script (RunContext Server or Legacy) that is cloned into one Actor per worker, with this body:

```lua
require(game:GetService("ReplicatedStorage").BallisticCast.Pipeline.ParallelWorker).start(script:GetActor(), script.Parent.Reply)
```

```lua
local ParallelPool = require(BallisticCast.Pipeline.ParallelPool)
local pool = ParallelPool.attach(caster.engine.scheduler, { template = game:GetService("ServerStorage").BallisticCastWorker })
```

By default you get 4 Actors, and they only kick in once there are enough projectiles to be worth it (around 2,500 to start, then it adjusts based on how long things actually take). These are the options if you want to change that:

```lua
ParallelPool.attach(caster.engine.scheduler, {
	template = workerScript, -- required
	parent = workspace,      -- where the Actor folder goes
	count = 4,
	minPerActor = 32,        -- smallest batch worth giving an Actor
	timeoutSec = 0.25,       -- if Actors take longer, run it serially
	actorThreshold = nil,    -- set a number to use a fixed cutoff
	actorThresholdOff = nil, -- turn back off below this (80% of the cutoff if unset)
	shardByCost = false,     -- balance by workload, for mixed fast and slow shots
	trackStats = false,      -- fills pool.lastStats, for benchmarking
})
```

## Pierce costs

Every bullet gets a budget (`pierceCap`) and every hit costs some of it. You set the prices:

```lua
local PierceTable = require(BallisticCast.Core.PierceTable)

PierceTable.byMaterial[Enum.Material.Wood] = 1
PierceTable.byMaterial[Enum.Material.Metal] = math.huge -- never pierced
```

`defaultCost` and `hitboxCost` are the base prices. `byMaterial` and `byTag` set them per material or tag (highest tag wins), and `byTarget[targetId]` gives one target its own armor. Costs above 0 round up, 0 or less is free.

For anything fancier, set `resolver` to a function. It only runs on the current thread, so for Actors pass a ModuleScript that returns a pure function to `PierceTable.setResolverModule`. Table changes reach Actors on their own.

## Spall

Want hits to throw off fragments? Turn it on in the config and fire with `Types.FlagBits.SPALL`:

```lua
spall = {
	count = 4,              -- fragments per hit, including the final one
	spread = 0.6,           -- cone around the surface normal, radians (max 1.4)
	speedScale = 0.3,       -- fraction of impact speed, then randomized 50-100%
	lifetime = 1,
	maxDepth = 1,           -- can fragments fragment?
	capacityFraction = 0.9, -- stop spawning when this full (active + queued)
}
```

Fragments inherit flags, drag and gravity, and replays produce the same ones. They start at the end of the tick, so a tiny bit of their path isn't collision checked. If the parent already ricocheted that tick, they use its speed from before the bounce.

## Error bound

Accuracy mostly comes down to `sagittaEpsilon`: collision checks follow the curve as straight segments, and that's how far they're allowed to stray (unless `maxSplits` cuts it off). Float precision and network rounding add a bit on top. With the Balanced preset, a 500 studs/s shot over 5 s stays within about 0.056 studs.

One thing to watch: if you give a spawn entry its own `startTime` instead of `batchT0`, it gets rounded to the millisecond. At 1000 studs/s that can be 0.5 studs, which is all of the default `rewindSlack`.

## Benchmarks

Time per `engine.step` on a Studio server, HighThroughput preset, 4 Actors.

![Step time, serial vs 4 Actors](benchmarks.svg)

Memory is about 200 bytes per projectile, so 250,000 of them add around 50 MB. The 1k Actor result was forced on; normally Actors wouldn't start that low.

Don't expect these numbers in a full game. The renderer was off and the world was one ground part with no hitboxes.

To reproduce: fixed dt 1/60, seed 1337, spawns over a 300 x 300 stud area at 20-80 studs, 100-600 studs/s, RICOCHET + VISIBLE, 6 s lifetime, 4000 x 4000 stud ground.

Enable `ServerScriptService.BallisticCastBench`, optionally set the `Include250k` attribute, and press Play. Results print to Output and are stored in the `Report` attribute.

## Known limitations

- Custom raycast hooks force serial stepping, since your callbacks can't run on Actors.
- World casts only support Raycast, Spherecast and Blockcast.
- A bullet stuck bouncing in a corner just stops there until its lifetime runs out. In the rare case it bounces over 64 times in one frame without repeating, it's removed and `Expired` fires.

## Changelog

### V6.1.0

- Debug output is now only set up when something actually uses it.
- Finished projectiles (expired, stopped or removed) are skipped right away, so Actors and serial behave the same.
- Fixed Actors using old world or pierce data after you changed it.
- An error inside a worker no longer leaves a step half finished.
- Fixed projectiles sometimes living past their lifetime or skipping a bit of movement between ticks.
- Raycast filters no longer leak from one cast to the next.
- Removed or destroyed parts now leave the WorldGrid immediately.

## License

MIT. See the header comment in each module.
