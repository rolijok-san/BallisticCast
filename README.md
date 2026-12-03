local README = {}
--[[
# crimoFD's

----------------------------------------------------------------------------------------------------------------------------------------------------------------
oooooooooo.        .o.       ooooo        ooooo        ooooo  .oooooo..o ooooooooooooo ooooo   .oooooo.     .oooooo.         .o.        .oooooo..o ooooooooooooo 
`888'   `Y8b      .888.      `888'        `888'        `888' d8P'    `Y8 8'   888   `8 `888'  d8P'  `Y8b   d8P'  `Y8b       .888.      d8P'    `Y8 8'   888   `8 
 888     888     .8"888.      888          888          888  Y88bo.           888       888  888          888              .8"888.     Y88bo.           888      
 888oooo888'    .8' `888.     888          888          888   `"Y8888o.       888       888  888          888             .8' `888.     `"Y8888o.       888      
 888    `88b   .88ooo8888.    888          888          888       `"Y8b      888       888  888          888            .88ooo8888.        `"Y8b      888      
 888    .88P  .8'     `888.   888       o  888       o  888  oo     .d8P      888       888  `88b    ooo  `88b    ooo   .8'     `888.  oo     .d8P      888      
o888bood8P'  o88o     o8888o o888ooooood8 o888ooooood8 o888o 8""88888P'      o888o     o888o  `Y8bood8P'   `Y8bood8P'  o88o     o8888o 8""88888P'      o888o     
----------------------------------------------------------------------------------------------------------------------------------------------------------------

<p align="center">
  <img alt="Luau strict and native" src="https://img.shields.io/badge/Luau-strict%20%2B%20native-00A2FF">
  <img alt="Release V6" src="https://img.shields.io/badge/release-V6-brightgreen">
  <img alt="License MIT" src="https://img.shields.io/badge/license-MIT-blue">
  <img alt="Deterministic" src="https://img.shields.io/badge/simulation-deterministic-orange">
</p>

Deterministic, strictly-typed projectile library for Roblox. Closed-form drag + gravity trajectories, swept collision, spatial grid acceleration, data-driven piercing, and optional Actor-based parallel stepping, built to stay fast at high projectile counts.

<p align="center">
  <a href="#installation">Install</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#presets">Presets</a> ·
  <a href="#configuration">Configuration</a> ·
  <a href="#parallel-stepping">Parallel</a> ·
  <a href="#pierce-costs">Piercing</a> ·
  <a href="#spall-deterministic-fragmentation">Spall</a> ·
  <a href="#error-bound">Error bound</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#changelog">Changelog</a>
</p>

> crimoFD 2026 | Release V6, following the Pathion Luau library and InvariantNet.

## Why BallisticCast?

| | |
|---|---|
| **Fast at scale** | 10,000 projectiles step in 18.4 ms p50 (22.9 ms p99) with 4 Actors, and 250,000 still step deterministically, see [Benchmarks](#benchmarks). |
| **Real drag physics** | Trajectories are solved analytically (closed-form LTI) rather than stepped with constant acceleration, so exponential drag, gravity, and ricochet rebasing have zero per-frame Euler drift. |
| **Swept collision** | Projectiles will not tunnel through thin or fast-moving hitboxes, combining analytical swept sphere and capsule tests against hitboxes with Raycast, Spherecast, and Blockcast against the world. |
| **Spatial grid acceleration** | HitboxGrid and WorldGrid keep collision cost tied to nearby geometry rather than total hitbox count. |
| **Built-in netcode** | Includes a binary wire codec (WireCodec) for spawning, rewind-validated client hit claims (HitHistory), and rate-limited owner-authorized resync without bolting on separate lag compensation. |
| **Actor-based parallelism** | Dispatches work to Actor VMs over fixed-stride buffers with barrier synchronization and automatic serial fallback. |
| **Data-driven piercing** | Evaluates pierce costs from material, tag, and target overrides against a per-projectile budget instead of relying solely on boolean callbacks. |
| **`--!strict` / `--!native` throughout** | Uses buffer-backed SoA storage with generational handles, finite-value guards, and cache-friendly layout. |

## How it works

```mermaid
flowchart LR
  F["Caster:Fire"] --> E[("EntityStore<br/>SoA buffers")]
  E --> S["Stepper"]
  S --> C["ClosedFormLTI<br/>+ CurvatureBound"]
  C --> W["SweptCollision<br/>HitboxGrid / WorldGrid"]
  W -->|"pierce / ricochet"| S
  W --> H["Hit / Expired signals"]
  S -.->|"useActors"| P["ParallelPool<br/>Actor VMs"]
  S --> R["Renderer"]
```

| Module | Role |
|---|---|
| ClosedFormLTI | Evaluates position and velocity analytically for arbitrary time offsets, with series fallbacks where math.exp loses precision on small arguments. |
| CurvatureBound | Splits each frame's span adaptively by sagitta error and chord length, so fast or curving projectiles never skip past geometry. |
| EntityStore | Keeps all projectile state in SoA binary buffers behind generational handles. |
| HitboxGrid / WorldGrid | Spatial hashing for hitboxes and coarse static occupancy plus dynamic part registration. |
| SweptCollision | Swept sphere/capsule tests against hitboxes and shape casts against the world. |
| ParallelPool / ParallelWorker / ParallelCodec | Dispatch jobs to Actor VMs through fixed-stride buffers (no table deep-copies across the VM boundary), with a barrier that applies results in order and falls back to serial evaluation if a batch times out. |
| WireCodec | Networking: quantized positions (1/1024-stud fixed point), hit claims validated against a rewind window, and rate-limited owner-authorized resync. |
| Stepper | Resumes a span after a hit chain from the first unresolved instant (up to 64 hops per span) on the serial, Actor and fallback paths alike; a periodic ricochet orbit (corner trap) is detected by state recurrence and settled deterministically at rest, and only a non-recurring orbit still unresolved after 64 hops frees the projectile through Expired. |

## Installation

1. Copy the `BallisticCast` folder into `ReplicatedStorage`.
2. Require `BallisticCast.Caster` and you're done, the Caster drives its own Heartbeat loop and rendering.

For spawn batches, hit claims, and resync, use the engine directly: `caster.engine` exposes the full API (spawn, step, render, buildSpawnBatchWire, and the wire codec).

Actor stepping additionally needs a worker template, see [Parallel stepping](#parallel-stepping).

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

`Fire` accepts optional overrides: `drag`, `lifetime`, `gravity` (Vector3), `startTime`, `flags`, `localId`, `castShape`, `castSize` (Vector3). A zero `direction` returns nil.

### Caster API

| Member | Description |
|---|---|
| `Fire(origin, direction, speed, overrides?)` | Returns a handle, or nil |
| `IsAlive(handle)` | Whether the projectile is still simulated |
| `PositionAt(handle)` | Its Vector3 position, or nil |
| `Despawn(handle)` | True if it removed the projectile |
| `SetDebug(level, trajectories?, wireStats?)` | Reconfigures the Debug module at runtime, does nothing if that module is absent |
| `Destroy()` | Stops the Heartbeat loop, clears both signals and destroys the Actor pool and renderer parts |
| `Hit(caster, handle, hit)` / `Expired(caster, handle)` | Signals with `Connect` and `Disconnect` |
| `caster.drag` / `caster.lifetime` | Per-shot defaults that `Fire` overrides use |

## Flags

Combine `Types.FlagBits` with `bit32.bor` and pass the result as `flags`:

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

- The default is VISIBLE. Passing `flags` replaces it, so include VISIBLE if the projectile should render.
- Only VISIBLE and DYNAMIC_WORLD are accepted from the wire (spawn batches and resync).

## Presets

Frozen engine configs in `BallisticCast.Presets`. Pass one straight to `Caster.new`, or `merge` overrides on top. Each sets capacity, hitboxCellSize, worldCellSize, useActors, enableRenderer, maxChordLength, sagittaEpsilon, maxSplits, pierceCap, ricochetCap, reentryEpsilon and defaultProjRadius.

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

<details open>
<summary><b>All Caster and engine fields</b></summary>

| Field | Default | Description |
|---|---|---|
| drag | 0 | Caster only: default exponential drag coefficient, overridable per `Fire` |
| lifetime | 5 | Caster only: default seconds before a projectile expires, overridable per `Fire` |
| capacity | -- | Preallocated entity slots |
| hitboxCellSize / worldCellSize | -- | Spatial hash cell sizes (smaller = finer queries) |
| useActors | false | Enable Actor-based parallel stepping |
| enableRenderer | false | Pooled part rendering with frustum culling |
| renderOptions | -- | Renderer table, see Render options |
| renderContainer / renderTemplate | -- | Where and what to render |
| maxChordLength | -- | Max segment length before substep splitting |
| sagittaEpsilon | -- | Max parabolic sagitta error before splitting |
| maxSplits | 8 | Substep split cap per span |
| pierceCap / ricochetCap | -- | Per-projectile budgets |
| reentryEpsilon | -- | Offset applied when rebasing after a ricochet |
| defaultProjRadius | -- | Default projectile radius for swept tests |
| defaultCastShape / defaultCastSize | "Spherecast" / -- | World cast shape ("Raycast", "Spherecast", "Blockcast") and size (Vector3 in `Caster`) |
| spall | -- | Fragmentation settings, see Spall |
| rewindWindowSec | 0.25 | Seconds of hitbox history kept for hit claims |
| rewindSlack | 0.5 | Studs of tolerance when validating a hit claim |
| maxClaimsPerSec | 60 | Hit claims accepted per player per second |
| maxResyncDesyncSec | 0.5 | Largest accepted gap between a resync timestamp and the server clock |
| resyncMinIntervalSec | 0.05 | Minimum time between resyncs of one projectile |
| maxResyncDriftStuds / maxResyncVelDrift | 5 / 50 | Position and velocity drift accepted per resync |
| maxResyncTotalDriftStuds / maxResyncTotalVelDrift | 20 / 200 | Position and velocity drift accepted from the first resync baseline |
| initialTime | -- | Starting simulation clock |
| debugVerbosity | "Off" | Caster only: "Off" / "Errors" / "Verbose" (requires Debug module) |
| debugTrajectories / debugWireStats | -- | Caster only: forwarded to the Debug module |
| perfStats / perfTextSize / perfTextColor | -- | Caster only: attaches the PerfStats readout |

Fields marked Caster only are read by `Caster.new`, not by `BallisticCast.new`.

</details>

### Render options

<details>
<summary><b>13 renderer fields</b></summary>

| Field | Default | Description |
|---|---|---|
| tracerMode | "Part" | "Part" moves pooled parts, "Beam" draws beams styled from the template |
| cullDistance | 2000 | Projectiles farther from the camera are not drawn |
| cullOffscreen | true | Skips projectiles outside the camera frustum |
| frustumPad | 8 | Studs of margin around the frustum |
| parkCFrame | CFrame.new(0, 100000, 0) | Where idle pooled parts are moved |
| bulkMoveChunk | 3000 | Max parts per BulkMoveTo call |
| warmDistance | lodDistance, else 250 | Distance where the WARM tier starts; 0 or less = never |
| lodDistance | 250 | Fallback for warmDistance |
| coldDistance | max(2 * warmDistance, 0.5 * cullDistance) | Distance where the COLD tier starts, never below warmDistance |
| warmStride / coldStride | 2 / 4 | Frames between updates of a WARM / COLD projectile |
| warmMode | "Step" | "Compact" also scales the projectile by warmScale and drops its trails |
| coldMode | "Step" | "Cull" hides COLD parts ("Part" tracer mode only) |
| warmScale | 0.5 | Size factor used by "Compact" |

</details>

### Parallel stepping

`ParallelPool.attach(scheduler, options)` requires `options.template`: a Script (RunContext Server or Legacy) that is cloned into one Actor per worker, with this body:

```lua
require(game:GetService("ReplicatedStorage").BallisticCast.Pipeline.ParallelWorker).start(script:GetActor(), script.Parent.Reply)
```

```lua
local ParallelPool = require(BallisticCast.Pipeline.ParallelPool)
local pool = ParallelPool.attach(caster.engine.scheduler, { template = game:GetService("ServerStorage").BallisticCastWorker })
```

Options of `ParallelPool.attach(scheduler, options)`:

| Option | Default | Description |
|---|---|---|
| `template` | required | Worker Script cloned into one Actor per worker |
| `parent` | workspace | Where the Actor folder is placed |
| `count` | 4 | Number of Actors |
| `minPerActor` | 32 | Minimum projectiles per chunk: the dense active range is cut into contiguous chunks of at least this size, at most one per Actor |
| `timeoutSec` | 0.25 | Barrier timeout, after which the batch is evaluated serially |
| `actorThreshold` | adaptive | Omit for the adaptive gate: pool.minCount starts at 2500 and is re-derived from EMAs of measured fixed, pack and worker evaluate cost, with one parallel probe tick every 10 s. A number pins the gate at that active projectile count instead |
| `actorThresholdOff` | 80% of `actorThreshold` | Pinned mode only: count below which the pool disengages |
| `shardByCost` | false | Cuts the chunks by estimated work instead of equal counts. A projectile weighs its estimated substep count for the span, the maximum of the chord split and the sagitta split over its own gravity, drag and speed, clamped to [1, maxSplits], the same split estimate the Stepper opens the span with. It adds one pass over the dense range per tick, so enable it only when fast and slow projectiles are mixed and a benchmark shows imbalance |
| `trackStats` | false | Fills pool.lastStats after every parallel tick with per-Actor estimated cost, projectile count and reply latency plus imbalance ratios, computing the weights even when shardByCost is off so the two sharding modes can be compared in a benchmark. Leave it off in production to skip the extra pass |

## Pierce costs

`Core.PierceTable` is plain data shared by the serial path and every Actor (changes are mirrored automatically):

- `defaultCost`, `hitboxCost`, `byMaterial[Enum.Material]`, `byTag[tag]` (highest matching tag wins).
- `byTarget[targetId]` overrides `hitboxCost` for one hitbox target (per-target armor).
- A cost above 0 is rounded up; a cost of 0 or less is a free pass that spends no budget; `math.huge` is impenetrable.
- `resolver` is a function that may return a number to override the table, but it only runs on the thread that set it. Use `PierceTable.setResolverModule(moduleScript)` with a ModuleScript that returns the function to run the same resolver on Actors too (it must be pure).
- `PierceTable.cost(hitKind, targetId, instance?, material?)` returns the resolved integer cost (`hitKind` is "Hitbox" for hitbox targets). `snapshot()`, `equal(a, b)` and `apply(snap)` are what ParallelPool uses to mirror the table to Actors; normal code never calls them.

## Spall (deterministic fragmentation)

Pass `spall = { count = 4 }` in the engine config (`BallisticCast.new` or `Caster.new`) and give a projectile `Types.FlagBits.SPALL`. Every hit of that projectile, the final one included, queues `count` children.

- `spread` (0.6): maximum half-angle in radians around the surface normal, capped at 1.4.
- `speedScale` (0.3): child speed as a fraction of the parent speed at impact, randomized between 50% and 100% of it.
- `lifetime` (1): seconds. `maxDepth` (1): generations. `capacityFraction` (0.9): share of capacity that active plus queued projectiles may not exceed.
- Direction and speed come from `Random.new` seeded with (slot, gen, hit index of that projectile), so a replay produces the same children, and the serial and Actor paths produce the same children in the same order.
- Children are spawned after the step, in hit order, at the impact point, and start at the end of that tick, so up to one tick of their path is not collision-tested. They inherit the parent's flags (SPALL recurses until maxDepth), drag and gravity.
- Growth is bounded by count to the power maxDepth fragments per root hit, and a hit spawns nothing when it would push active plus queued projectiles past the capacity fraction.
- The parent speed is read from the stored trajectory, so after a ricochet in the same tick it is the pre-bounce speed.

## Error bound

<details>
<summary><b>Guarantee, terms and worked example</b></summary>

Every position the library produces stays within epsilon of the exact closed-form trajectory of the state the server holds, with epsilon(t) <= eps_curv + eps_f32 + eps_wire(t) at projectile age t:

- eps_curv = max(sagittaEpsilon, A * dt^2 / (8 * maxSplits^2)), with A = |g| + |k| * |v| at the start of the span and dt the span. The chord that collision tests never leaves the arc by more than sagittaEpsilon unless maxSplits caps the split count (measured on 4000 random cases without the cap: worst 0.91 x sagittaEpsilon). Speed gained under gravity inside one span is not in A, a second-order omission of about |k| * |g| * dt.
- eps_f32 = 2^-24 * |p|. Spans and hit candidates carry Luau vectors, which are single precision: 0.0003 studs at 5000 studs from the origin, 0.006 at 100000. It overtakes the wire term beyond about 14000 studs.
- eps_wire(t) = (sqrt(3) / 2048) * (1 + t) + 0.0005 * |v0| + t^2 / 2 * (dg + |v0| * dk). The first term is the 1/1024-stud rounding of the spawn position and velocity (sqrt(3) / 2048 = 0.000846 each, and the velocity error grows with age by at most t). The second applies only to entries whose startTime differs from batchT0, because offsetMs is rounded to 1 ms. The third is drag and gravity travelling as f32: dg = 2^-24 * |g|, dk = 2^-24 * |k|.
- A hit claim adds the same 0.000846 studs of position rounding and a normal error of at most sqrt(3) / (2 * 32767) = 2.64e-5 rad (measured 2.57e-5).

Example: Balanced preset (sagittaEpsilon 0.05), 500 studs/s, 5 s, startTime equal to batchT0, within 5000 studs: about 0.05 + 0.0003 + 0.0054 = 0.056 studs, dominated by the sagitta term. A per-entry startTime at 1000 studs/s can cost 0.5 studs by itself, the whole default rewindSlack, so align startTime to batchT0 or raise rewindSlack. The server's cross-CPU exp drift margin (0.01 to 0.1 studs) is a separate tolerance and is not part of the sum.

</details>

## Benchmarks

Measured with the bundled `BallisticCastBench` script (Studio server, HighThroughput preset, fixed dt = 1/60, seed 1337): projectiles spawned over a 300 x 300 stud area at 20-80 studs, speeds 100-600 studs/s, RICOCHET + VISIBLE flags, 6 s lifetime, over a 4000 x 4000 stud ground, 4 Actors. Reported step time is the wall time of `engine.step`, Actor barrier wait included:

| Active projectiles | Serial p50 | Actors p50 | Improvement | Actors p99 |
|---|---|---|---|---|
| 1,000 | 2.5 ms | 2.0 ms | ~17% | 3.9 ms |
| 10,000 | 22.7 ms | 18.4 ms | ~19% | 22.9 ms |
| 250,000 | 532 ms | 369 ms | ~31% | 448 ms |

- 1,000 simultaneous projectiles step in ~2 ms, about 12% of a 60 Hz frame budget, collision and ricochet chains included.
- 10,000 projectiles fit a 30 Hz step budget with headroom (18.4 ms p50, 22.9 ms p99); that is an entire server-wide artillery barrage in one Caster.
- 250,000 projectiles, far past any realistic game load, still step deterministically: 369 ms p50 with Actors, and the serial path alone handles it at 532 ms. Nothing degrades, tunnels, or desyncs at scale; it just gets slower.
- Actor stepping pays off more as counts grow (~17% at 1K to ~31% at 250K with 4 Actors) because the fixed dispatch/barrier overhead amortizes. Cost sharding (`shardByCost`) only helps when fast and slow projectiles are mixed; with uniform speeds it is neutral to slightly worse, matching the 1.00 cost imbalance measured here.
- Spawn cost is tiny: 250,000 projectiles add ~50 MB of heap total (about 200 bytes each in the SoA buffers), and 10,000 spawn in ~1 MB.

The bench is reproducible: enable `ServerScriptService.BallisticCastBench`, optionally set the `Include250k` attribute for the 250,000-projectile case, press Play, and the full table prints to Output (also stored in the script's Report attribute).

What these numbers do not measure: they are step time only, with the renderer disabled and an empty hitbox grid (one static ground part), so budget for BulkRenderer part updates, dense hitbox grids, pierce chains, and mid-step world changes separately. The bench also pins the Actor gate at 0 to force parallel stepping at every count; the pool's adaptive gate defaults to engaging around 2,500 active projectiles because packing and barrier overhead can eat the gain below that, so treat the 1K Actor row as a forced configuration rather than what the pool would choose in production.

## Known limitations

- Custom raycast hooks still force serial stepping when Actors are enabled because user callbacks cannot run safely on worker VMs.
- World casts are limited to Raycast, Spherecast, and Blockcast (no arbitrary Shapecast template).
- Corner-trapped ricochet orbits are handled automatically by state recurrence detection (settling at rest at the last rebase point to expire naturally at lifetime end), while only a non-recurring orbit still unresolved after 64 hops in a single span is freed early through `Expired` regardless of `ricochetCap`.

## Changelog (V6)

<details open>
<summary><b>V6</b></summary>

Added:

- Spall (deterministic fragmentation): pass a `spall` config to `BallisticCast.new` and give projectiles the new `Types.FlagBits.SPALL` flag; every hit queues `count` children with RNG seeded from (slot, gen, hit index), so replays and the serial/Actor paths produce identical fragments in the same order. Growth is bounded by `count^maxDepth` and a `capacityFraction` gate.
- Corner-trap ricochet handling: the Stepper detects periodic ricochet orbits via state recurrence (window of 16 rebases) and settles the projectile deterministically at rest to expire naturally; only a non-recurring orbit still unresolved after 64 hops frees the projectile through `Expired`.
- Span resume after hit chains: a span resumes from the first unresolved instant (up to 64 hops per span) identically on the serial, Actor, and fallback paths.
- Per-projectile cast shapes: `castShape` / `castSize` overrides on `Fire`, stored per-slot in EntityStore, replacing the single default shape. New `defaultCastShape` / `defaultCastSize` engine config.
- Wall-thickness-aware piercing: SweptCollision reverse-raycasts the hit instance to measure wall thickness and scales pierce cost and re-entry advance accordingly.
- ParallelPool adaptive gate: `actorThreshold` now defaults to an adaptive threshold re-derived from EMA cost measurements (one parallel probe tick every 10 s); pin a number to fix the gate. New `shardByCost` (cost-estimated sharding for mixed-speed loads) and `trackStats` (fills `pool.lastStats`) options.
- PierceTable: `byTarget` per-target armor overrides, `setResolverModule` for running resolvers on Actors, `snapshot` / `equal` / `apply` for pool sync, and free passes (a cost of 0 or less spends no budget).
- Wire versioning: `WIRE_VERSION = 4` with `version` and `decodeError` fields on all wire messages, plus claim rate limiting (`maxClaimsPerSec`) and resync drift validation (`rewindWindowSec`, `rewindSlack`, `resyncMinIntervalSec`, and the resync drift limits).
- WorldGrid: dynamic instance tracking (`getDynamicExclude`) and Amanatides & Woo DDA traversal for long-segment static occupancy checks.
- EntityStore: buffer-backed free-slot stack, bidirectional slot/server ID maps, `kill` with generation validation, and `allocFailures` tracking.
- Engine hardening: spawn validation (drag, flags, localId, cast shape, duplicate localIds), spawn batch truncation at 1024 entries, `xpcall`-wrapped stepping with a re-entrancy guard, and deferred handle releases during stepping.
- Renderer options: `bulkMoveChunk` and `lodDistance` for chunked BulkMoveTo and far-projectile LOD.
- ClosedFormLTI rewritten: 9-term Horner-form series with a single `KT_SERIES` threshold (0.04) replacing the multi-branch epsilon-regime evaluation.
- HitHistory: dynamic ring sizing from the rewind window, hash-based slot lookup instead of linear search, and a 0.25 s max sample-span gap check.

Changed:

- Caster Heartbeat loop now sub-steps (max 0.1 s per step) so long frame hitches don't produce one giant span.
- Ricochets no longer carry velocity; the Stepper reflects the integrator velocity at the hit instant.
- Hit claim validation uses the projectile's effective radius (Spherecast-aware) instead of the default radius, and validates position quantization and duplicate targets.
- `applyResyncWire` validates drift against the expected trajectory and rejects resync after expiry.
- exp drift tolerance damping factor capped at 60 (was 16).
- Resync flag safety via `CLIENT_SAFE_FLAGS_MASK`.

Fixed:

- `getPositionAt` clamps query time to the projectile's valid lifetime range instead of extrapolating.
- Resync no longer accepted for expired projectiles, and drift is checked against the predicted trajectory rather than just the reported position.
- FixedPoint quantization returns nil on out-of-range instead of silently clamping.
- Rebuild storms prevented in the hitbox controller via a deferred rebuild queue.
- Killed entities are correctly skipped in both the serial and Actor result application paths.

</details>

## License

MIT | see the header comment in each module; or one as they are the same :b
]]
return README