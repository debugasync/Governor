# Governor

Adaptive quality for Roblox. Measures the client's frame time and scales the systems you register to hold a target frame rate.

Roblox graphics quality is a single 1 to 10 gauge covering engine level work like shadows, textures and render distance. It does not cover game specific costs like particles, NPC update rates or custom effects, and the level Automatic selects is not readable from a script.

Governor operates on game systems instead. Each system is registered with a set of tiers, and Governor selects a tier per system based on measured frame time.

## how it works

Frame deltas are sampled every RenderStepped into a ring buffer. Once a second it takes the 95th percentile frame time. A percentile is used instead of an average so short stalls are not averaged out.

If the frame rate is under target, it drops one tier on the highest priority system still above its floor. If the frame rate is over target by more than the headroom margin, it raises one tier on the lowest priority system still below its ceiling.

After any change the samples are cleared and decisions pause for a cooldown. The old samples reflect the tier that was just replaced, and without the pause the tiers oscillate.

A single frame slower than `PanicFrameTime` triggers an immediate downward step without waiting for the interval, so a sudden cliff like a large explosion is handled in one frame rather than after a full second of measurement.

When two adjacent tiers of a system straddle the target, one too slow and one too fast, raising and dropping it repeatedly would oscillate. After a system is dropped it is blocked from raising for `RaiseBackoff` seconds, and if a raise is undone by a drop soon after, that block doubles up to `RaiseBackoffMax`. The system settles on the lower of the two tiers.

## use

```lua
local Governor = require(game.ReplicatedStorage.Governor)

Governor.Configure({ TargetFrameRate = 60 })

Governor.Register({
    Name = "Particles",
    Priority = 3,
    Tiers = {0, 0.5, 1},
    Apply = function(Value)
        ParticleScale = Value
    end
})

Governor.Register({
    Name = "NpcUpdateRate",
    Priority = 2,
    Tiers = {10, 30, 60},
    Apply = function(Value)
        NpcHertz = Value
    end
})

Governor.Register({
    Name = "Tracers",
    Priority = 1,
    Tiers = {false, true},
    Apply = function(Value)
        TracersEnabled = Value
    end
})

Governor.Prime()
Governor.Start()
```

Tiers are ordered cheapest first. Index 1 is the floor, the last index is the richest. `Apply` runs with the tier value and its index whenever the tier changes, including once at registration.

`Priority` orders which system moves first. Higher priority is dropped before lower and restored after it.

`Prime` sets an opening tier from the device. Mobile starts at the floor, console mid, desktop at the top.

## manual override

`SetTier` forces a system to a tier. `Lock` excludes it from automatic changes so a manual choice holds.

```lua
Governor.SetTier("Particles", 3)
Governor.Lock("Particles", true)
```

## persistence

`Snapshot` returns a table of system name to tier index. `Restore` applies one. A settled snapshot can be saved to a datastore and restored on the next join, so the client resumes at its previous tiers instead of converging again.

```lua
local Saved = Governor.Snapshot()

Governor.Restore(Saved)
```

## pause

`Pause` stops sampling and deciding. `Resume` clears the samples and continues after a cooldown. Frame time during a loading screen or cutscene does not reflect gameplay, so pausing keeps it out of the measurements.

```lua
Governor.Pause()
Governor.Resume()
```

## stability

Governor is stable once no tier has changed for `StableAfter` seconds. `OnStable` fires on entering that state and `OnUnstable` on leaving it.

```lua
Governor.OnStable(function()
    print("settled at", Governor.GetFrameRate())
end)
```

## api

| call | does |
| --- | --- |
| Configure(Options) | override config |
| Register(Definition) | add a system, returns it |
| Unregister(Name) | remove a system |
| Clear() | remove every system |
| Start() | begin sampling and deciding |
| Stop() | disconnect |
| Prime() | set opening tiers from device, returns the device kind |
| Step() | run one decision by hand |
| SetTier(Name, Tier) | force a tier |
| GetTier(Name) | returns tier index and value |
| Lock(Name, Locked) | exclude from automatic changes |
| Snapshot() | table of system name to tier index |
| Restore(Snapshot) | apply a snapshot |
| GetSystems() | array of registered names |
| Each(Callback) | iterate name, tier, value, locked |
| Pause() | stop sampling and deciding |
| Resume() | continue after a cooldown |
| IsPaused() | boolean |
| IsStable() | boolean |
| OnStable(Callback) | fires on entering the stable state |
| OnUnstable(Callback) | fires on leaving it |
| GetFrameRate() | current percentile frame rate, nil until enough samples |
| Stats() | table of Rate, MinRate, MaxRate, Changes, Uptime, Idle |
| OnChanged(Callback) | fires on every tier change |
| Report() | printable state summary |

Config keys: `TargetFrameRate`, `Interval`, `Cooldown`, `Percentile`, `Headroom`, `Window`, `PanicFrameTime`, `StableAfter`, `RaiseBackoff`, `RaiseBackoffMax`.

## limitations

- Client only. It measures render frames.
- It only scales what you register. It cannot touch the engine graphics gauge, that property is not writable from a script.
- It cannot attribute a drop to a specific system. It orders changes by the `Priority` values passed in.
- One tier change per interval, except the panic path which can drop once per frame.
- A tier change only helps if that system's frame cost differs across its tiers.

## license

MIT
