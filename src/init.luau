-- Governor

-- Variables
local Floor = math.floor
local Clamp = math.clamp
local Min = math.min
local Huge = math.huge
local Create = table.create
local Remove = table.remove
local Sort = table.sort
local Clock = os.clock
local Format = string.format
local Concat = table.concat

local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")

local RenderStepped = RunService.RenderStepped


-- Constants
local SampleLimit = 240
local MinimumSamples = 30


-- Configuration
local Config = {
    TargetFrameRate = 60,
    Interval = 1,
    Cooldown = 2,
    Percentile = 0.95,
    Headroom = 0.2,
    Window = 120,
    PanicFrameTime = 0.25,
    StableAfter = 5,
    RaiseBackoff = 6,
    RaiseBackoffMax = 60
}


-- Namespaces
local Governor = {}

local Samples = {}
local Systems = {}
local Device = {}
local Stats = {}

local Connection
local Accumulator = 0
local HoldUntil = 0
local Paused = false
local Stable = false

local ChangedCallback
local StableCallback
local UnstableCallback


-- Samples
do
    Samples.Buffer = Create(SampleLimit, 0)
    Samples.Scratch = Create(SampleLimit, 0)
    Samples.Index = 0
    Samples.Count = 0

    Samples.Reset = function()
        Samples.Index = 0
        Samples.Count = 0
    end

    Samples.Push = function(Delta)
        local Window = Clamp(Config.Window, MinimumSamples, SampleLimit)

        Samples.Index += 1

        if Samples.Index > Window then
            Samples.Index = 1
        end

        Samples.Buffer[Samples.Index] = Delta

        if Samples.Count < Window then
            Samples.Count += 1
        end
    end

    Samples.Percentile = function(Fraction)
        local Count = Samples.Count

        if Count < MinimumSamples then
            return nil
        end

        local Scratch = Samples.Scratch

        for i = 1, Count do
            Scratch[i] = Samples.Buffer[i]
        end

        for i = Count + 1, SampleLimit do
            Scratch[i] = nil
        end

        Sort(Scratch)

        local Position = Clamp(Floor(Count * Fraction) + 1, 1, Count)

        return Scratch[Position]
    end

    Samples.FrameRate = function()
        local FrameTime = Samples.Percentile(Config.Percentile)

        if not FrameTime or FrameTime <= 0 then
            return nil
        end

        return 1 / FrameTime
    end
end


-- Stats
do
    Stats.Changes = 0
    Stats.LastChange = 0
    Stats.Start = 0
    Stats.MinRate = Huge
    Stats.MaxRate = 0

    Stats.Reset = function()
        Stats.Changes = 0
        Stats.LastChange = Clock()
        Stats.Start = Clock()
        Stats.MinRate = Huge
        Stats.MaxRate = 0
    end

    Stats.Note = function()
        Stats.Changes += 1
        Stats.LastChange = Clock()
    end

    Stats.Observe = function(Rate)
        if Rate < Stats.MinRate then
            Stats.MinRate = Rate
        end

        if Rate > Stats.MaxRate then
            Stats.MaxRate = Rate
        end
    end

    Stats.Uptime = function()
        return Clock() - Stats.Start
    end

    Stats.Idle = function()
        return Clock() - Stats.LastChange
    end

    Stats.Snapshot = function()
        return {
            Changes = Stats.Changes,
            Uptime = Stats.Uptime(),
            Idle = Stats.Idle(),
            MinRate = Stats.MinRate == Huge and 0 or Stats.MinRate,
            MaxRate = Stats.MaxRate,
            Rate = Samples.FrameRate() or 0
        }
    end
end


-- Device
do
    Device.Detect = function()
        if GuiService:IsTenFootInterface() then
            return "Console"
        end

        if UserInputService.TouchEnabled and not UserInputService.KeyboardEnabled then
            return "Mobile"
        end

        return "Desktop"
    end

    Device.StartingTier = function(System, Kind)
        local Highest = #System.Tiers

        if Kind == "Mobile" then
            return 1
        end

        if Kind == "Console" then
            return Clamp(Floor((Highest + 1) / 2), 1, Highest)
        end

        return Highest
    end
end


-- Systems
do
    Systems.List = {}
    Systems.Index = 0
    Systems.ByName = {}

    Systems.Register = function(Definition)
        assert(Definition.Name, "a registered system needs a Name")
        assert(Definition.Tiers and #Definition.Tiers > 0, "a registered system needs at least one tier")
        assert(Definition.Apply, "a registered system needs an Apply callback")

        if Systems.ByName[Definition.Name] then
            return Systems.ByName[Definition.Name]
        end

        local System = {
            Name = Definition.Name,
            Tiers = Definition.Tiers,
            Priority = Definition.Priority or 1,
            Apply = Definition.Apply,
            Tier = Clamp(Definition.Tier or #Definition.Tiers, 1, #Definition.Tiers),
            Locked = Definition.Locked or false,
            RaiseBlockUntil = 0,
            RaiseBackoff = Config.RaiseBackoff,
            LastRaise = 0
        }

        Systems.Index += 1
        Systems.List[Systems.Index] = System
        Systems.ByName[System.Name] = System

        Systems.Commit(System)

        return System
    end

    Systems.Unregister = function(Name)
        local System = Systems.ByName[Name]

        if not System then
            return
        end

        Systems.ByName[Name] = nil

        for i = 1, Systems.Index do
            if Systems.List[i] == System then
                Remove(Systems.List, i)
                Systems.Index -= 1
                break
            end
        end
    end

    Systems.Commit = function(System)
        System.Apply(System.Tiers[System.Tier], System.Tier)

        if ChangedCallback then
            ChangedCallback(System.Name, System.Tiers[System.Tier], System.Tier)
        end
    end

    Systems.SetTier = function(System, Tier)
        Tier = Clamp(Tier, 1, #System.Tiers)

        if Tier == System.Tier then
            return false
        end

        System.Tier = Tier
        Systems.Commit(System)
        Stats.Note()

        return true
    end

    Systems.MarkRaised = function(System)
        System.LastRaise = Clock()
    end

    Systems.MarkDropped = function(System)
        if Clock() - System.LastRaise < Config.Cooldown * 2 then
            System.RaiseBackoff = Min(System.RaiseBackoff * 2, Config.RaiseBackoffMax)
        end

        System.RaiseBlockUntil = Clock() + System.RaiseBackoff
    end

    Systems.NextDownward = function()
        local Choice

        for i = 1, Systems.Index do
            local System = Systems.List[i]

            if System.Locked or System.Tier <= 1 then
                continue
            end

            if not Choice then
                Choice = System
                continue
            end

            if System.Priority > Choice.Priority then
                Choice = System
            elseif System.Priority == Choice.Priority and System.Tier > Choice.Tier then
                Choice = System
            end
        end

        return Choice
    end

    Systems.NextUpward = function()
        local Choice
        local Now = Clock()

        for i = 1, Systems.Index do
            local System = Systems.List[i]

            if System.Locked or System.Tier >= #System.Tiers or Now < System.RaiseBlockUntil then
                continue
            end

            if not Choice then
                Choice = System
                continue
            end

            if System.Priority < Choice.Priority then
                Choice = System
            elseif System.Priority == Choice.Priority and System.Tier < Choice.Tier then
                Choice = System
            end
        end

        return Choice
    end
end


-- Decisions
do
    Governor.Step = function()
        if Clock() < HoldUntil then
            return
        end

        local FrameRate = Samples.FrameRate()

        if not FrameRate then
            return
        end

        local Target = Config.TargetFrameRate

        if FrameRate < Target then
            local System = Systems.NextDownward()

            if System and Systems.SetTier(System, System.Tier - 1) then
                Systems.MarkDropped(System)
                Samples.Reset()
                HoldUntil = Clock() + Config.Cooldown
            end

            return
        end

        if FrameRate > Target * (1 + Config.Headroom) then
            local System = Systems.NextUpward()

            if System and Systems.SetTier(System, System.Tier + 1) then
                Systems.MarkRaised(System)
                Samples.Reset()
                HoldUntil = Clock() + Config.Cooldown
            end
        end
    end

    Governor.Panic = function()
        if Clock() < HoldUntil then
            return
        end

        local System = Systems.NextDownward()

        if System and Systems.SetTier(System, System.Tier - 1) then
            Systems.MarkDropped(System)
            Samples.Reset()
            HoldUntil = Clock() + Config.Cooldown
        end
    end

    Governor.UpdateStability = function()
        local ShouldBeStable = Systems.Index > 0
            and not Paused
            and Stats.Idle() >= Config.StableAfter

        if ShouldBeStable and not Stable then
            Stable = true

            if StableCallback then
                StableCallback()
            end
        elseif not ShouldBeStable and Stable then
            Stable = false

            if UnstableCallback then
                UnstableCallback()
            end
        end
    end
end


-- Api
do
    Governor.Configure = function(Options)
        for Key, Value in next, Options do
            Config[Key] = Value
        end
    end

    Governor.Register = function(Definition)
        return Systems.Register(Definition)
    end

    Governor.Unregister = function(Name)
        Systems.Unregister(Name)
    end

    Governor.OnChanged = function(Callback)
        ChangedCallback = Callback
    end

    Governor.GetFrameRate = function()
        return Samples.FrameRate()
    end

    Governor.GetTier = function(Name)
        local System = Systems.ByName[Name]

        if not System then
            return nil
        end

        return System.Tier, System.Tiers[System.Tier]
    end

    Governor.SetTier = function(Name, Tier)
        local System = Systems.ByName[Name]

        if not System then
            return
        end

        Systems.SetTier(System, Tier)
    end

    Governor.Lock = function(Name, Locked)
        local System = Systems.ByName[Name]

        if not System then
            return
        end

        System.Locked = Locked ~= false
    end

    Governor.Snapshot = function()
        local Result = {}

        for i = 1, Systems.Index do
            local System = Systems.List[i]
            Result[System.Name] = System.Tier
        end

        return Result
    end

    Governor.Restore = function(Snapshot)
        for Name, Tier in next, Snapshot do
            local System = Systems.ByName[Name]

            if System then
                Systems.SetTier(System, Tier)
            end
        end

        Samples.Reset()
        HoldUntil = Clock() + Config.Cooldown
    end

    Governor.GetSystems = function()
        local Names = {}

        for i = 1, Systems.Index do
            Names[i] = Systems.List[i].Name
        end

        return Names
    end

    Governor.Each = function(Callback)
        for i = 1, Systems.Index do
            local System = Systems.List[i]
            Callback(System.Name, System.Tier, System.Tiers[System.Tier], System.Locked)
        end
    end

    Governor.Clear = function()
        for i = Systems.Index, 1, -1 do
            Systems.ByName[Systems.List[i].Name] = nil
            Systems.List[i] = nil
        end

        Systems.Index = 0
    end

    Governor.Pause = function()
        Paused = true
        Samples.Reset()
    end

    Governor.Resume = function()
        if not Paused then
            return
        end

        Paused = false
        Samples.Reset()
        HoldUntil = Clock() + Config.Cooldown
    end

    Governor.IsPaused = function()
        return Paused
    end

    Governor.IsStable = function()
        return Stable
    end

    Governor.OnStable = function(Callback)
        StableCallback = Callback
    end

    Governor.OnUnstable = function(Callback)
        UnstableCallback = Callback
    end

    Governor.Stats = function()
        return Stats.Snapshot()
    end

    Governor.Prime = function()
        local Kind = Device.Detect()

        for i = 1, Systems.Index do
            local System = Systems.List[i]

            if not System.Locked then
                Systems.SetTier(System, Device.StartingTier(System, Kind))
            end
        end

        Samples.Reset()
        HoldUntil = Clock() + Config.Cooldown

        return Kind
    end

    Governor.Report = function()
        local Lines = {}
        local FrameRate = Samples.FrameRate()

        local State = "settling"

        if Paused then
            State = "paused"
        elseif Stable then
            State = "stable"
        end

        Lines[1] = Format(
            "governor  %s  %.1f fps (target %d)  %s",
            Device.Detect(),
            FrameRate or 0,
            Config.TargetFrameRate,
            State
        )

        Lines[2] = Format(
            "  min %.0f  max %.0f  changes %d  up %.0fs",
            Stats.MinRate == Huge and 0 or Stats.MinRate,
            Stats.MaxRate,
            Stats.Changes,
            Stats.Uptime()
        )

        for i = 1, Systems.Index do
            local System = Systems.List[i]

            Lines[i + 2] = Format(
                "  %-18s %s  (%d/%d)%s",
                System.Name,
                tostring(System.Tiers[System.Tier]),
                System.Tier,
                #System.Tiers,
                System.Locked and "  locked" or ""
            )
        end

        return Concat(Lines, "\n")
    end

    Governor.Start = function()
        assert(RunService:IsClient(), "Governor measures render frames and only runs on the client")

        if Connection then
            return
        end

        Accumulator = 0
        HoldUntil = Clock() + Config.Cooldown
        Stats.Reset()

        Connection = RenderStepped:Connect(function(Delta)
            if Paused then
                return
            end

            Samples.Push(Delta)

            if Config.PanicFrameTime > 0 and Delta > Config.PanicFrameTime then
                Governor.Panic()
                Accumulator = 0
                return
            end

            Accumulator += Delta

            if Accumulator < Config.Interval then
                return
            end

            Accumulator = 0

            local FrameRate = Samples.FrameRate()

            if FrameRate then
                Stats.Observe(FrameRate)
            end

            Governor.Step()
            Governor.UpdateStability()
        end)
    end

    Governor.Stop = function()
        if not Connection then
            return
        end

        Connection:Disconnect()
        Connection = nil

        Samples.Reset()
    end
end


return Governor
