-- Run from the plugin directory: lua tests/device_control.lua <empty temporary directory>
local proto = require("protocol")
local data_dir = assert(arg[1])
local policy_path = data_dir .. "/SkydimoControllerPolicy.json"
local first = { name = "Generic peripheral", vendor = "Vendor", location = "HID: VID_1234&PID_AAAA&MI_01&Col03#7&abc123&0&0002#{hid}",
    key = "Vendor|Generic peripheral||vid_1234&pid_aaaa&mi_01#7&abc123&0" }
local second = { name = first.name, vendor = first.vendor, location = "HID: VID_1234&PID_AAAA&MI_01&Col03#7&def456&0&0002#{hid}",
    key = "Vendor|Generic peripheral||vid_1234&pid_aaaa&mi_01#7&def456&0" }
local pci = { name = "PCI light", vendor = "Board", location = "PCI: bus 1", serial = "pci-1", key = "Board|PCI light|pci-1" }
local detected = { first, second, pci }
local controllers = {}

local function descriptor(device)
    -- Neither HID nor PCI exposes an Off mode.
    local payload = proto.pack_u32(device == pci and 0 or 5)
        .. proto.pack_string(device.name) .. proto.pack_string(device.vendor)
        .. proto.pack_string("") .. proto.pack_string("")
        .. proto.pack_string(device.serial or "") .. proto.pack_string(device.location)
        .. proto.pack_u16(0) .. proto.pack_u32(0)
        .. proto.pack_u16(1) .. proto.pack_string("Light") .. proto.pack_u32(1)
        .. string.rep(proto.pack_u32(1), 3) .. proto.pack_u16(0)
        .. proto.pack_u16(0) .. proto.pack_u32(0)
        .. proto.pack_u16(1) .. proto.pack_string("LED") .. proto.pack_u32(0)
        .. proto.pack_u16(1) .. proto.pack_u32(0)
        .. proto.pack_u16(0) .. proto.pack_u32(0)
    return proto.pack_u32(#payload + 4) .. payload
end

local inbox = ""
local writes = {}
local registered = {}
local snapshot
local spawns = 0
local rescans = 0
local function reply(index, command, payload)
    inbox = inbox .. proto.build_packet(index, command, payload)
end

local function detect()
    local file = assert(io.open(policy_path, "rb"))
    local policy = ext.json_decode(file:read("*a"))
    file:close()
    local excluded = {}
    for _, key in ipairs(policy.disabled) do excluded[key] = true end
    controllers = {}
    for _, device in ipairs(detected) do
        if not excluded[device.key] then controllers[#controllers + 1] = device end
    end
    file = assert(io.open(policy_path .. ".applied", "wb"))
    file:write(policy.revision)
    file:close()
end

local function write_all(_, packet)
    local header = assert(proto.parse_header(packet))
    local index, command = header.dev_idx, header.pkt_id
    if command == proto.REQUEST_PROTOCOL_VERSION then
        reply(0, command, proto.pack_u32(5))
    elseif command == proto.REQUEST_CONTROLLER_COUNT then
        reply(0, command, proto.pack_u32(#controllers))
    elseif command == proto.REQUEST_CONTROLLER_DATA then
        reply(index, command, descriptor(assert(controllers[index + 1])))
    elseif command == proto.REQUEST_RESCAN_DEVICES then
        rescans = rescans + 1
        detect()
    elseif command == proto.RGBCONTROLLER_SETCUSTOMMODE or command == proto.RGBCONTROLLER_UPDATELEDS then
        writes[#writes + 1] = { assert(controllers[index + 1]), command }
    elseif command ~= proto.SET_CLIENT_NAME then
        error("Unexpected OpenRGB command " .. command)
    end
end

local encoded = { ["[]"] = {} }
local next_json = 0
local function noop() end
ext = {
    data_dir = data_dir,
    net = { tcp = {
        connect = function() return 1 end,
        close = noop,
        write_all = write_all,
        read_exact = function(_, size)
            assert(#inbox >= size, "Missing mock SDK response")
            local result = inbox:sub(1, size)
            inbox = inbox:sub(size + 1)
            return result
        end,
    } },
    spawn_process = function(_, args)
        assert(table.concat(args, " "):find("--skydimo-controller-policy " .. policy_path, 1, true))
        spawns = spawns + 1
        detect()
        return 1
    end,
    kill_process = noop,
    is_process_alive = function() return true end,
    log = noop,
    warn = noop,
    error = error,
    notify = noop,
    notify_persistent = noop,
    dismiss_persistent = noop,
    sleep = noop,
    page_emit = function(message)
        if message.type == "devices_snapshot" then snapshot = message.devices end
    end,
    register_device = function(device) registered[device.controller_port] = true end,
    remove_extension_device = function(port) registered[port] = nil end,
    json_encode = function(value)
        if type(value) == "string" then return string.format("%q", value) end
        next_json = next_json + 1
        local token = "fixture JSON object " .. next_json
        encoded[token] = value
        return token
    end,
    json_decode = function(value)
        if encoded[value] then return encoded[value] end
        local revision = value:match('^{"revision":"([^"]+)","disabled":%[%]}$')
        return { revision = assert(revision, value), disabled = {} }
    end,
}

local bridge = require("init")
bridge.on_start()
bridge.on_page_message({ type = "bootstrap" })
local first_port, second_port, pci_port = snapshot[1].controller_port, snapshot[2].controller_port, snapshot[3].controller_port
assert(registered[first_port] and registered[second_port] and registered[pci_port])

local function toggle(port, disabled)
    bridge.on_page_message({ type = "toggle_device", controller_port = port, disabled = disabled })
end
local function frame(port)
    bridge.on_device_frame(port, { zone0 = { 255, 0, 0 } })
end
local function saved_port(device)
    for _, row in ipairs(snapshot) do
        if row.disabled and row.location == device.location then return row.controller_port end
    end
    error("Missing saved device")
end

writes = {}
toggle(first_port, true)
local excluded_first = saved_port(first)
assert(spawns == 1 and rescans == 1 and #controllers == 2)
assert(not registered[first_port] and registered[second_port] and registered[pci_port])
for _, write in ipairs(writes) do assert(write[1] ~= first) end
writes = {}
toggle(excluded_first, true)
frame(first_port)
frame(second_port)
assert(rescans == 1 and #writes == 1 and writes[1][1] == second and writes[1][2] == proto.RGBCONTROLLER_UPDATELEDS)

toggle(pci_port, true)
local excluded_pci = saved_port(pci)
assert(#controllers == 1 and registered[second_port] and not registered[pci_port])
toggle(second_port, true)
local excluded_second = saved_port(second)
assert(#controllers == 0 and spawns == 1 and #snapshot == 3)

-- Saved switches survive an empty SDK list, a new server, and USB collection changes.
bridge.on_stop()
first.location = "HID: VID_1234&PID_AAAA&MI_01&Col05#7&abc123&0&0004#{hid}"
bridge.on_start()
assert(#controllers == 0 and #snapshot == 3 and spawns == 2)
toggle(excluded_pci, false)
assert(#controllers == 1 and controllers[1] == pci and registered[pci_port])
toggle(excluded_second, false)
assert(#controllers == 2 and registered[second_port] and registered[pci_port])
toggle(excluded_first, false)
assert(#controllers == 3 and #snapshot == 3)
local restored = snapshot[1].controller_port
assert(restored ~= first_port and registered[restored])
writes = {}
frame(restored)
assert(#writes == 1 and writes[1][1] == first)
assert(spawns == 2, "Changing a policy must not restart the OpenRGB process")
print("Controller release passed (HID, same model, PCI, zero enabled, restart, and re-enable)")
