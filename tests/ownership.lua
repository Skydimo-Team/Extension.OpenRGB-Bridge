-- Run with Lua 5.4 from the bridge repository root.
local files, decoded = {}, { ["[]"] = {} }

local function encode(value)
    if type(value) == "string" then return ("%q"):format(value) end
    if type(value) ~= "table" then return tostring(value) end
    local pairs_encoded = {}
    for key, item in pairs(value) do
        pairs_encoded[#pairs_encoded + 1] = encode(key) .. "=" .. encode(item)
    end
    table.sort(pairs_encoded)
    local encoded = "{" .. table.concat(pairs_encoded, ",") .. "}"
    decoded[encoded] = value
    return encoded
end

ext = {
    data_dir = "bridge",
    json_encode = encode,
    json_decode = function(value) return assert(decoded[value], value) end,
}

io.open = function(path, mode)
    if mode == "rb" and not files[path] then return nil, "not found", 2 end
    return {
        read = function() return files[path] end,
        write = function(_, value) files[path] = value; return true end,
        close = function() return true end,
    }
end
os.getenv = function() return nil end
os.remove = function(path)
    if not files[path] then return nil, "not found", 2 end
    files[path] = nil
    return true
end

local ownership = require("ownership")
local snapshot = "bridge/SkydimoProbes.json"
local policy = "bridge/SkydimoProbePolicy.json"
local saved = "bridge/disabled_devices.json"
local keyboard = { vendor = "Vendor", name = "Keyboard", serial = "", location = "HID: interface-1", key = "hid:interface-1" }
local another = { vendor = "Vendor", name = "Keyboard", serial = "", location = "HID: interface-2", key = "hid:interface-2" }
local mouse = { vendor = "Other", name = "Mouse", serial = "123", location = "HID: interface-3", key = "hid:interface-3" }
local memory_a = { vendor = "RAM", name = "RAM", serial = "1", location = "I2C: slot1", key = "dimm:shared" }
local memory_b = { vendor = "RAM", name = "RAM", serial = "2", location = "I2C: slot2", key = "dimm:shared" }
local function probe(...)
    files[snapshot] = encode({ complete = true, valid = true, devices = { ... } })
end
local function exclusions()
    ownership.prepare_server()
    return ext.json_decode(files[policy]).excluded
end

ownership.load()
probe(keyboard, another, mouse, memory_a, memory_b)
local changed, record = ownership.set_disabled("keyboard", keyboard, true)
assert(changed and record.probe == keyboard.key)
assert(ownership.disabled_identity(keyboard) and not ownership.disabled_identity(another))
local mouse_changed, mouse_record = ownership.set_disabled("mouse", mouse, true)
assert(mouse_changed and mouse_record.probe == mouse.key)
local shared_changed, shared_record = ownership.set_disabled("memory_a", memory_a, true)
assert(shared_changed and shared_record.probe == memory_a.key and not ownership.hardware_excluded(shared_record))
assert(not ownership.disabled_identity(memory_b))
local rules = exclusions()
assert(rules[keyboard.key] and rules[mouse.key] and not rules[another.key] and not rules[memory_a.key])
probe(another, memory_a, memory_b)
local second_changed, second_record, group_excluded = ownership.set_disabled("memory_b", memory_b, true)
assert(second_changed and group_excluded and ownership.hardware_excluded(shared_record))
assert(exclusions()[memory_a.key])
local group_reenabled, _, group_changed = ownership.set_disabled("openrgb-disabled://" .. second_record.identity, nil, false)
assert(group_reenabled and group_changed and not exclusions()[memory_a.key])

ownership.load()
assert(ownership.disabled_identity(keyboard) and ownership.disabled_identity(mouse))
local reenabled = ownership.set_disabled("openrgb-disabled://" .. record.identity, nil, false)
assert(reenabled and not ownership.disabled_identity(keyboard))
rules = exclusions()
assert(not rules[keyboard.key] and rules[mouse.key])

files[saved] = encode({ "Vendor|Keyboard|" })
ownership.load()
assert(not ownership.bind_legacy_disable(keyboard, { keyboard, another }))
assert(ownership.bind_legacy_disable(keyboard, { keyboard, mouse }))
rules = exclusions()
assert(rules[keyboard.key] and not rules[another.key])
print("Device isolation policy tests passed.")
