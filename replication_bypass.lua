-- ============================================================
-- replication_bypass.lua
-- Six independent bypass vectors. Stack or isolate per game.
-- Loaded by executor loader; expects ReplicationInjector on getgenv()
-- ============================================================

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local LocalPlayer = Players.LocalPlayer

-- executor globals
local hookfunction      = hookfunction or detour_function or replaceclosure
local getrawmetatable   = getrawmetatable or debug.getmetatable
local getnamecallmethod = getnamecallmethod or function() return nil end
local setreadonly       = setreadonly or make_writeable or function() end
local getgenv           = getgenv or function() return _G end
local newcclosure       = newcclosure or function(f) return f end
local checkcaller       = checkcaller or function() return false end

local BYPASS = {}
getgenv().Bypass = BYPASS

-- ============================================================
-- VECTOR 1: PROPERTY SPOOFING
-- Hook __index / __newindex on Player & Humanoid so server-side
-- reads get fake values. Common targets:
--   - WalkSpeed, JumpPower (speed hacks)
--   - Health, MaxHealth (godmode)
--   - Position / CFrame (teleport)
--   - Character.HumanoidRootPart.Velocity (fly)
-- ============================================================

BYPASS.spoofed = {
    WalkSpeed = 100,
    JumpPower = 250,
    Health = math.huge,
    MaxHealth = math.huge,
}

BYPASS.spoofEnabled = false

local spoofedMT = getrawmetatable(game)
local oldIndex = spoofedMT.__index
local oldNewIndex = spoofedMT.__newindex

setreadonly(spoofedMT, false)

spoofedMT.__index = newcclosure(function(self, key)
    if BYPASS.spoofEnabled and not checkcaller() then
        local sp = BYPASS.spoofed[key]
        if sp ~= nil then
            local ok, val = pcall(oldIndex, self, key)
            if ok and val ~= nil then
                return sp
            end
        end
    end
    return oldIndex(self, key)
end)

spoofedMT.__newindex = newcclosure(function(self, key, value)
    if BYPASS.spoofEnabled and not checkcaller() then
        -- block server-side writes to spoofed props
        if BYPASS.spoofed[key] ~= nil then
            return
        end
    end
    return oldNewIndex(self, key, value)
end)

setreadonly(spoofedMT, true)

function BYPASS.enableSpoof() BYPASS.spoofEnabled = true end
function BYPASS.disableSpoof() BYPASS.spoofEnabled = false end

function BYPASS.setSpoof(key, value) BYPASS.spoofed[key] = value end

print("[V1] property spoofing hooks ready")

-- ============================================================
-- VECTOR 2: REMOTE ARGUMENT FORGERY (serialization layer)
-- Intercept outbound remote calls at __namecall, rewrite args
-- before they hit the wire. Rules table maps
-- {remoteName -> function(args) -> args}
-- ============================================================

BYPASS.forgeRules = {}

function BYPASS.addForgeRule(remoteName, fn)
    BYPASS.forgeRules[remoteName] = fn
    print("[V2] forge rule added for " .. remoteName)
end

-- hook into existing __namecall if ReplicationInjector is present,
-- otherwise install a fresh one
local namecallMT = getrawmetatable(game)
local oldNC = namecallMT.__namecall
setreadonly(namecallMT, false)

namecallMT.__namecall = newcclosure(function(self, ...)
    local method = getnamecallmethod()
    local args = {...}

    if checkcaller() then
        return oldNC(self, ...)
    end

    if method == "FireServer" or method == "InvokeServer" then
        local ok, name = pcall(function() return self.Name end)
        if ok and name and BYPASS.forgeRules[name] then
            local ruleOk, newArgs = pcall(BYPASS.forgeRules[name], args)
            if ruleOk and type(newArgs) == "table" then
                return oldNC(self, unpack(newArgs))
            end
        end
    end

    return oldNC(self, ...)
end)

setreadonly(namecallMT, true)

print("[V2] arg forgery hook ready")

-- ============================================================
-- VECTOR 3: SENDER IDENTITY SPOOF
-- Replace LocalPlayer / LocalPlayer.UserId references in outbound
-- args with another player's. Server sees them as sender.
-- Only works if the game passes sender in args (bad practice
-- but extremely common in older games).
-- ============================================================

BYPASS.spoofSenderTo = nil   -- set to a Player object

function BYPASS.setSender(p) BYPASS.spoofSenderTo = p end
function BYPASS.clearSender() BYPASS.spoofSenderTo = nil end

local senderMT = getrawmetatable(game)
local oldNC2 = senderMT.__namecall
setreadonly(senderMT, false)

senderMT.__namecall = newcclosure(function(self, ...)
    local method = getnamecallmethod()
    local args = {...}

    if checkcaller() or not BYPASS.spoofSenderTo then
        return oldNC2(self, ...)
    end

    if method == "FireServer" or method == "InvokeServer" then
        for i, v in ipairs(args) do
            if v == LocalPlayer then
                args[i] = BYPASS.spoofSenderTo
            elseif type(v) == "number" and v == LocalPlayer.UserId then
                args[i] = BYPASS.spoofSenderTo.UserId
            elseif type(v) == "string" and v == LocalPlayer.Name then
                args[i] = BYPASS.spoofSenderTo.Name
            end
        end
        return oldNC2(self, unpack(args))
    end

    return oldNC2(self, ...)
end)

setreadonly(senderMT, true)

print("[V3] sender spoof ready")

-- ============================================================
-- VECTOR 4: RATE-LIMIT EVASION
-- Fire a remote N times with jittered delays so server-side
-- cooldowns miss it. Targets FixedRate counters or naive
-- `if tick() - last < X then return end` checks.
-- ============================================================

function BYPASS.burst(remote, times, args, opts)
    opts = opts or {}
    local minDelay = opts.minDelay or 0.001
    local maxDelay = opts.maxDelay or 0.01
    local onFire = opts.onFire

    times = times or 10
    args = args or {}

    for i = 1, times do
        local ok, err = pcall(function()
            remote:FireServer(unpack(args))
        end)
        if not ok then
            warn("[V4] burst fire " .. i .. " failed: " .. tostring(err))
            break
        end
        if onFire then pcall(onFire, i) end
        local delay = minDelay + math.random() * (maxDelay - minDelay)
        task.wait(delay)
    end
    print("[V4] burst complete: " .. times .. " fires")
end

-- mutate args each fire (useful for damage-spam with different values)
function BYPASS.burstMutate(remote, times, mutateFn, opts)
    opts = opts or {}
    opts.onFire = function(i)
        local ok, newArgs = pcall(mutateFn, i)
        if ok and type(newArgs) == "table" then
            pcall(function() remote:FireServer(unpack(newArgs)) end)
        end
    end
    BYPASS.burst(remote, times, {}, opts)
end

print("[V4] rate-limit evasion ready")

-- ============================================================
-- VECTOR 5: INSTANCE INJECTION VIA Instance.new HOOK
-- Catch Instance.new calls so client-side objects that look
-- server-made can be created. Only useful on games that
-- replicate client-made instances (rare, but exists in older
-- engine versions & custom replication).
-- ============================================================

local oldInstanceNew = Instance.new

Instance.new = newcclosure(function(className, parent)
    local inst = oldInstanceNew(className, parent)
    if BYPASS.injectOnCreate then
        pcall(BYPASS.injectOnCreate, inst, className)
    end
    return inst
end)

BYPASS.injectOnCreate = nil

function BYPASS.setInjector(fn)
    BYPASS.injectOnCreate = fn
    print("[V5] instance injector set")
end

-- sample injector: make spawned parts look server-authored
function BYPASS.defaultInjector(inst, className)
    if className == "Part" or className == "MeshPart" then
        pcall(function()
            inst:SetAttribute("ServerCreated", true)
        end)
    end
end

print("[V5] Instance.new hook ready")

-- ============================================================
-- VECTOR 6: RAW NETWORKCLIENT / REPLICATOR HOOKS
-- Hook service-level send/receive if exposed. Bypasses the
-- __namecall path entirely — lowest level available without
-- a custom DLL.
-- ============================================================

local function hookServiceMethod(serviceName, methodName, label)
    local svc = game:GetService(serviceName)
    if not svc then return false end
    local ok, fn = pcall(function() return svc[methodName] end)
    if not ok or type(fn) ~= "function" then return false end

    local old = fn
    local ok2 = pcall(function()
        svc[methodName] = newcclosure(function(self, ...)
            local args = {...}
            if not checkcaller() then
                local t = {}
                for i = 1, math.min(#args, 5) do t[i] = tostring(args[i]) end
                print(string.format("[V6-%s] %s(%s)", label, methodName,
                    table.concat(t, ", ")))
            end
            return old(self, unpack(args))
        end)
    end)
    if ok2 then
        print("[V6] hooked " .. serviceName .. "." .. methodName)
        return true
    end
    return false
end

pcall(hookServiceMethod, "NetworkClient",     "Send",    "NC")
pcall(hookServiceMethod, "NetworkClient",     "Receive", "NC")
pcall(hookServiceMethod, "NetworkReplicator", "Send",    "NR")

-- ============================================================
-- PUBLIC API
-- ============================================================

print("[BYPASS] all six vectors ready")
print("  BYPASS.enableSpoof() / setSpoof(k,v)         -- V1")
print("  BYPASS.addForgeRule(name, fn)                -- V2")
print("  BYPASS.setSender(player) / clearSender()     -- V3")
print("  BYPASS.burst(remote, times, args, opts)      -- V4")
print("  BYPASS.setInjector(fn)                       -- V5")
print("  -- V6 hooks auto-installed, check console --")
