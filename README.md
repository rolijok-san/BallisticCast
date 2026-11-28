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

deterministic, strictly-typed projectile library for Roblox. Closed-form drag + gravity trajectories, swept collision, spatial grid acceleration, data-driven piercing, and optional Actor-based parallel stepping, built to stay fast at high projectile counts.

> crimoFD 2026 | Release V5.11.0, following the Pathion Luau library and InvariantNet.

## How it works

! ClosedFormLTI evaluates position and velocity analytically for arbitrary time offsets, with series fallbacks where math.exp loses precision on small arguments.
! CurvatureBound splits each frame's span adaptively by sagitta error and chord length, so fast or curving projectiles never skip past geometry.
! EntityStore keeps all projectile state in SoA binary buffers behind generational handles.
! HitboxGrid / WorldGrid provide spatial hashing for hitboxes and coarse static occupancy plus dynamic part registration.
! SweptCollision performs swept sphere/capsule tests against hitboxes and shape casts against the world.
! ParallelPool / ParallelWorker / ParallelCodec dispatch jobs to Actor VMs through fixed-stride buffers (no table deep-copies across the VM boundary), with a barrier that applies results in order and falls back to serial evaluation if a batch times out.
! WireCodec handles networking: quantized positions (1/1024-stud fixed point), hit claims validated against a rewind window, and rate-limited owner-authorized resync.

## Quick start

```lua
local BallisticCast = game:GetService("ReplicatedStorage").BallisticCast
local Caster = require(BallisticCast.Caster)

local caster = Caster.new({
	drag = 0.35, -- exponential drag coefficient
	lifetime = 5, -- seconds before a projectile expires
	pierceCap = 4, -- pierce budget per projectile
	ricochetCap = 3,
	useActors = true, -- parallel stepping (see Known Limitations at the bottom)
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

local pos = caster:PositionAt(handle)
caster:Despawn(handle)
caster:Destroy()```


`Fire` accepts optional overrides: `drag`, `lifetime`, `gravity` (Vector3), `startTime`, `flags`, `localId`.

## Installation

1. Copy the `BallisticCast` folder into `ReplicatedStorage`.
2. Require `BallisticCast.Caster` and you're done, the Caster drives its own Heartbeat loop and rendering.

For spawn batches, hit claims, and resync, use the engine directly: `caster.engine` exposes the full API (spawn, step, render, buildSpawnBatchWire, and the wire codec).

## Configuration

| Field | Default | Description |
|---|---|---|
| drag | 0 | Exponential drag coefficient applied to all projectiles |
| lifetime | 5 | Seconds before a projectile expires |
| capacity | -- | Preallocated entity slots |
| hitboxCellSize / worldCellSize | -- | Spatial hash cell sizes (smaller = finer queries) |
| useActors | false | Enable Actor-based parallel stepping |
| enableRenderer | false | Pooled part rendering with frustum culling |
| renderContainer / renderTemplate | -- | Where and what to render |
| maxChordLength | -- | Max segment length before substep splitting |
| sagittaEpsilon | -- | Max parabolic sagitta error before splitting |
| maxSplits | 8 | Substep split cap per span |
| pierceCap / ricochetCap | -- | Per-projectile budgets |
| reentryEpsilon | -- | Offset applied when rebasing after a ricochet |
| defaultProjRadius | -- | Default projectile radius for swept tests |
| initialTime | -- | Starting simulation clock |
| debugVerbosity | "Off" | "Off" / "Errors" / "Verbose" (requires Debug module) |

Presets (HighFidelity, Balanced, ...) are available in "BallisticCast.Presets".

## Why use this over conventional projectile libraries?

! Real drag physics; Trajectories are solved analytically (closed-form LTI), not stepped with constant acceleration. Exponential drag, gravity, and ricochet rebasing are exact, no per-frame Euler drift, ever.
! Swept collision; Projectiles can't tunnel through thin or fast-moving hitboxes. Analytical swept sphere and capsule tests against hitboxes, plus Raycast / Spherecast / Blockcast against the world.
! Spatial grid acceleration; HitboxGrid and WorldGrid mean collision cost scales with what's nearby, not with how many hitboxes exist.
! Built-in netcode; Binary wire codec (WireCodec) for spawning, client hit claims with server-side rewind validation (HitHistory), and rate-limited resync. No need to bolt on your own lag compensation.
! Actor-based parallelism; Optional parallel dispatch across Actor VMs with a fixed-stride buffer wire format, barrier synchronization, and a safe serial fallback.
! Data-driven piercing; Pierce costs per material and per tag (Concrete = 2, Metal = 3, DiamondPlate = 4, Armor tag = 4...), with a budget per projectile, not just a boolean callback.
! --!strict / --!native throughout; SoA buffer-backed entity storage with generational handles (no use-after-free), finite-value guards, and cache-friendly memory layout.

## Known limitations

- A custom raycast hook forces serial stepping even when Actors are enabled... user callbacks can't run safely on worker VMs.
- Cast shapes are Raycast / Spherecast / Blockcast; no arbitrary Shapecast template.

## License

MIT | see the header comment in each module; or one as they are the same :b
]]
return README