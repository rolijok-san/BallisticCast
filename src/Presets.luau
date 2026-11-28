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

    Frozen numerical and throughput configuration presets for crimo's BallisticCast usage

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

export type PresetConfig = {
	capacity: number,
	hitboxCellSize: number,
	worldCellSize: number,
	useActors: boolean,
	enableRenderer: boolean,
	maxChordLength: number,
	sagittaEpsilon: number,
	maxSplits: number,
	pierceCap: number,
	ricochetCap: number,
	reentryEpsilon: number,
	defaultProjRadius: number,
}

export type OverrideConfig = {
	capacity: number?,
	hitboxCellSize: number?,
	worldCellSize: number?,
	useActors: boolean?,
	enableRenderer: boolean?,
	maxChordLength: number?,
	sagittaEpsilon: number?,
	maxSplits: number?,
	pierceCap: number?,
	ricochetCap: number?,
	reentryEpsilon: number?,
	defaultProjRadius: number?,
}

export type PresetsTable = {
	HighFidelity: PresetConfig,
	Balanced: PresetConfig,
	HighThroughput: PresetConfig,
	ServerAuthoritative: PresetConfig,
	merge: (preset: PresetConfig, overrides: OverrideConfig?) -> PresetConfig,
}

local HighFidelity: PresetConfig = {
	capacity = 10240,
	hitboxCellSize = 12,
	worldCellSize = 24,
	useActors = false,
	enableRenderer = true,
	maxChordLength = 24,
	sagittaEpsilon = 0.015,
	maxSplits = 16,
	pierceCap = 4,
	ricochetCap = 4,
	reentryEpsilon = 5e-4,
	defaultProjRadius = 0,
}
table.freeze(HighFidelity :: any)

local Balanced: PresetConfig = {
	capacity = 10240,
	hitboxCellSize = 16,
	worldCellSize = 32,
	useActors = false,
	enableRenderer = true,
	maxChordLength = 64,
	sagittaEpsilon = 0.05,
	maxSplits = 8,
	pierceCap = 4,
	ricochetCap = 3,
	reentryEpsilon = 1e-3,
	defaultProjRadius = 0,
}
table.freeze(Balanced :: any)

local HighThroughput: PresetConfig = {
	capacity = 20480,
	hitboxCellSize = 24,
	worldCellSize = 48,
	useActors = true,
	enableRenderer = true,
	maxChordLength = 128,
	sagittaEpsilon = 0.15,
	maxSplits = 4,
	pierceCap = 2,
	ricochetCap = 2,
	reentryEpsilon = 2e-3,
	defaultProjRadius = 0,
}
table.freeze(HighThroughput :: any)

local ServerAuthoritative: PresetConfig = {
	capacity = 10240,
	hitboxCellSize = 16,
	worldCellSize = 32,
	useActors = true,
	enableRenderer = false,
	maxChordLength = 48,
	sagittaEpsilon = 0.03,
	maxSplits = 12,
	pierceCap = 4,
	ricochetCap = 3,
	reentryEpsilon = 1e-3,
	defaultProjRadius = 0,
}
table.freeze(ServerAuthoritative :: any)

local function mergePresets(preset: PresetConfig, overrides: OverrideConfig?): PresetConfig
	local out: PresetConfig = {
		capacity = preset.capacity,
		hitboxCellSize = preset.hitboxCellSize,
		worldCellSize = preset.worldCellSize,
		useActors = preset.useActors,
		enableRenderer = preset.enableRenderer,
		maxChordLength = preset.maxChordLength,
		sagittaEpsilon = preset.sagittaEpsilon,
		maxSplits = preset.maxSplits,
		pierceCap = preset.pierceCap,
		ricochetCap = preset.ricochetCap,
		reentryEpsilon = preset.reentryEpsilon,
		defaultProjRadius = preset.defaultProjRadius,
	}

	if overrides ~= nil then
		if overrides.capacity ~= nil then out.capacity = overrides.capacity end
		if overrides.hitboxCellSize ~= nil then out.hitboxCellSize = overrides.hitboxCellSize end
		if overrides.worldCellSize ~= nil then out.worldCellSize = overrides.worldCellSize end
		if overrides.useActors ~= nil then out.useActors = overrides.useActors end
		if overrides.enableRenderer ~= nil then out.enableRenderer = overrides.enableRenderer end
		if overrides.maxChordLength ~= nil then out.maxChordLength = overrides.maxChordLength end
		if overrides.sagittaEpsilon ~= nil then out.sagittaEpsilon = overrides.sagittaEpsilon end
		if overrides.maxSplits ~= nil then out.maxSplits = overrides.maxSplits end
		if overrides.pierceCap ~= nil then out.pierceCap = overrides.pierceCap end
		if overrides.ricochetCap ~= nil then out.ricochetCap = overrides.ricochetCap end
		if overrides.reentryEpsilon ~= nil then out.reentryEpsilon = overrides.reentryEpsilon end
		if overrides.defaultProjRadius ~= nil then out.defaultProjRadius = overrides.defaultProjRadius end
	end

	return out
end

local Presets: PresetsTable = {
	HighFidelity = HighFidelity,
	Balanced = Balanced,
	HighThroughput = HighThroughput,
	ServerAuthoritative = ServerAuthoritative,
	merge = mergePresets,
}
table.freeze(Presets :: any)

return Presets