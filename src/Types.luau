--!strict
--[[
 crimoFD 2026 presents...
oooooooooo.        .o.       ooooo        ooooo        ooooo  .oooooo..o ooooooooooooo ooooo   .oooooo.     .oooooo.         .o.        .oooooo..o ooooooooooooo 
`888'   `Y8b      .888.      `888'        `888'        `888' d8P'    `Y8 8'   888   `8 `888'  d8P'  `Y8b   d8P'  `Y8b       .888.      d8P'    `Y8 8'   888   `8 
 888     888     .8"888.      888          888          888  Y88bo.           888       888  888          888              .8"888.     Y88bo.           888      
 888oooo888'    .8' `888.     888          888          888   `"Y8888o.       888       888  888          888             .8' `888.     `"Y8888o.       888      
 888    `88b   .88ooo8888.    888          888          888       `"Y8b      888       888  888          888            .88ooo8888.        `"Y8b      888      
 888    .88P  .8'     `888.   888       o  888       o  888  oo     .d8P      888       888  `88b    ooo  `88b    ooo   .8'     `888.  oo     .d8P      888      
o888bood8P'  o88o     o8888o o888ooooood8 o888ooooood8 o888o 8""88888P'      o888o     o888o  `Y8bood8P'   `Y8bood8P'  o88o     o8888o 8""88888P'      o888o     

    Shared structs, enums/flags, handles, wire records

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

export type ProjectileHandle = {
	id: number,
	gen: number,
}

export type HitKind = "Hitbox" | "StaticWorld" | "DynamicWorld"

export type HitboxShapeKind = "Sphere" | "Capsule"

export type HitboxRecord = {
	id: number,
	kind: HitboxShapeKind,
	center: vector,
	axisEnd: vector,
	radius: number,
	velocity: vector,
	lastSeenTick: number,
}

export type CastShape = "Raycast" | "Spherecast" | "Blockcast"

export type SpawnEntryWire = {
	id: number,
	localId: number?,
	gen: number,
	offsetMs: number,
	lifeMs: number,
	pos0QX: number,
	pos0QY: number,
	pos0QZ: number,
	vel0QX: number,
	vel0QY: number,
	vel0QZ: number,
	drag: number,
	gravX: number,
	gravY: number,
	gravZ: number,
	flags: number,
	castShape: CastShape,
	castSize: vector?,
}

export type SpawnBatchWire = {
	version: number,
	decodeError: string?,
	batchT0: number,
	entries: { SpawnEntryWire },
}

export type HitClaimWire = {
	version: number,
	decodeError: string?,
	id: number,
	gen: number,
	hitKind: HitKind,
	targetId: number,
	tClaim: number,
	posQX: number,
	posQY: number,
	posQZ: number,
	normalQX: number,
	normalQY: number,
	normalQZ: number,
}

export type HitConfirmWire = {
	version: number,
	decodeError: string?,
	id: number,
	gen: number,
	hitKind: HitKind,
	targetId: number,
	tHit: number,
	posQX: number,
	posQY: number,
	posQZ: number,
	normalQX: number,
	normalQY: number,
	normalQZ: number,
}

export type ResyncWire = {
	version: number,
	decodeError: string?,
	id: number,
	gen: number,
	tSync: number,
	posQX: number,
	posQY: number,
	posQZ: number,
	velQX: number,
	velQY: number,
	velQZ: number,
	flags: number,
}

export type HitCandidate = {
	tHit: number,
	distanceSq: number,
	hitKind: HitKind,
	targetId: number,
	position: vector,
	normal: vector,
}

local Types = {}

Types.WireMagic = table.freeze({
	SPAWN = 0xBC,
	HIT_CLAIM = 0xBD,
	HIT_CONFIRM = 0xBE,
	RESYNC = 0xBF,
})
Types.WIRE_VERSION = 4
Types.MAX_LOCAL_ID = 0xFFFFFFFE
Types.CastShapeId = table.freeze({
	Raycast = 1,
	Spherecast = 2,
	Blockcast = 3,
})
Types.CastShapeName = table.freeze({ "Raycast" :: CastShape, "Spherecast" :: CastShape, "Blockcast" :: CastShape })
Types.MAX_CAST_SIZE = 512

Types.FlagBits = table.freeze({
	PIERCING = 1,
	RICOCHET = 2,
	OPT_IN_FIELD = 4,
	VISIBLE = 8,
	DYNAMIC_WORLD = 16,
	CLIENT_PREDICTED = 32,
	SPALL = 64,
})

Types.HitKindId = table.freeze({
	NONE = 0,
	HITBOX = 1,
	STATIC_WORLD = 2,
	DYNAMIC_WORLD = 3,
})

return Types