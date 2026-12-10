-------------------------------------------------------------------
-- OpenRGB Bridge Extension
--
-- Connects to a local OpenRGB server via TCP and bridges its devices
-- into Light as virtual controllers. Rendered frames are forwarded
-- to OpenRGB via the UpdateLEDs packet.
--
-- When the extension starts it automatically launches a bundled
-- OpenRGB instance in server mode, connects to it, and syncs
-- devices. Manual scan triggers an OpenRGB hardware rescan.
-------------------------------------------------------------------
local proto = require("protocol")
local tcp = ext.net.tcp

local OPENRGB_HOST = "127.0.0.1"
local OPENRGB_PORT = 6742
local CONNECT_TIMEOUT_MS = 3000
local RECV_TIMEOUT_MS = 5000
local RESCAN_TIMEOUT_MS = 30000
local CLIENT_NAME = "Skydimo"
local PROTOCOL_VERSION = 5
local NOTIFICATION_TITLE = "notifications.title"

local function i18n(key, args)
    local value = { key = key }
    if args then
        value.args = args
    end
    return value
end

local function notify_i18n(description_key, level, args)
    ext.notify(NOTIFICATION_TITLE, i18n(description_key, args), level)
end

local function notify_persistent_i18n(id, description_key, args)
    ext.notify_persistent(id, NOTIFICATION_TITLE, i18n(description_key, args))
end

-- State
local conn = nil                -- TCP connection handle
local server_protocol = 0       -- Negotiated protocol version
local devices = {}              -- controller_port -> { dev_idx, info, device_path }
local registered_ports = {}     -- Ordered list of registered port names
local pending_device_list_update = false
local openrgb_process = nil     -- Process handle for the bundled OpenRGB instance
local sync_devices              -- Forward declaration (used by connect_and_sync)
local disconnect                -- Forward declaration (used by connect_and_sync)

local disabled_devices = {}     -- set of saved device identities
local conflict_rules = {}       -- "vid" -> { processes = { ... }, troubleshooting_url = string? }
local DISABLED_FILE = "disabled_devices.json"
local POLICY_FILE = ext.data_dir .. "/SkydimoControllerPolicy.json"
local policy_revision = 0
local CONFLICTING_EXE_FILE = "conflicting_exe.csv"
local RESOURCE_DIR = ext.resource_dir or ext.data_dir

local function trim(value)
    return tostring(value or ""):match("^%s*(.-)%s*$")
end

local function load_disabled_devices()
    local path = ext.data_dir .. "/" .. DISABLED_FILE
    local f = io.open(path, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, list = pcall(ext.json_decode, raw)
    if ok and type(list) == "table" then
        disabled_devices = {}
        for _, port in ipairs(list) do
            if type(port) == "string" then
                disabled_devices[port] = true
            elseif type(port) == "table" and type(port.identity) == "string" then
                disabled_devices[port.identity] = port
            end
        end
    end
end

local function parse_csv_line(line)
    local fields = {}
    local i = 1
    local len = #line

    while i <= len do
        local field = ""
        if line:sub(i, i) == '"' then
            i = i + 1
            while i <= len do
                local ch = line:sub(i, i)
                if ch == '"' then
                    if line:sub(i + 1, i + 1) == '"' then
                        field = field .. '"'
                        i = i + 2
                    else
                        i = i + 1
                        break
                    end
                else
                    field = field .. ch
                    i = i + 1
                end
            end
            if line:sub(i, i) == "," then
                i = i + 1
            end
        else
            local comma = line:find(",", i, true)
            if comma then
                field = line:sub(i, comma - 1)
                i = comma + 1
            else
                field = line:sub(i)
                i = len + 1
            end
        end
        fields[#fields + 1] = trim(field)
    end

    return fields
end

local function normalize_hex_id(value)
    local normalized = trim(value):lower():gsub("^0x", "")
    if normalized:match("^[0-9a-f][0-9a-f][0-9a-f][0-9a-f]$") then
        return normalized
    end
    return nil
end

local function split_process_list(value)
    local processes = {}
    for part in trim(value):gmatch("[^|;]+") do
        local process = trim(part)
        if process ~= "" then
            processes[#processes + 1] = process
        end
    end
    return processes
end

local function normalize_header(value)
    return trim(value):lower():gsub("[^%w]+", "_")
end

local function build_conflict_header_map(fields)
    local map = {}
    for index, field in ipairs(fields) do
        local name = normalize_header(field)
        if name == "vid" or name == "vendor_id" then
            map.vid = index
        elseif name == "exe" or name == "executable" or name == "process" or name == "processes"
            or name == "conflicting_exe"
            or name == "conflicting_processes"
        then
            map.exe = index
        elseif name == "url" or name == "troubleshooting_url" or name == "troubleshooting" then
            map.troubleshooting_url = index
        end
    end
    if map.vid and map.exe then
        return map
    end
    return nil
end

local function add_conflict_rule(vid, processes, troubleshooting_url)
    if not vid or #processes == 0 then
        return
    end

    local rule = conflict_rules[vid]
    if not rule then
        rule = { processes = {}, troubleshooting_url = nil }
        conflict_rules[vid] = rule
    end

    local seen = {}
    for _, process in ipairs(rule.processes) do
        seen[process:lower()] = true
    end
    for _, process in ipairs(processes) do
        local normalized = trim(process)
        local lookup = normalized:lower()
        if normalized ~= "" and not seen[lookup] then
            rule.processes[#rule.processes + 1] = normalized
            seen[lookup] = true
        end
    end

    local url = trim(troubleshooting_url)
    if url ~= "" then
        rule.troubleshooting_url = url
    end
end

local function load_conflict_rules()
    conflict_rules = {}

    local path = RESOURCE_DIR .. "/" .. CONFLICTING_EXE_FILE
    local f = io.open(path, "r")
    if not f then
        return
    end

    local header_map = nil
    local first_data_row = true
    for line in f:lines() do
        if not line:match("^%s*$") and not line:match("^%s*#") then
            local fields = parse_csv_line(line)
            local skip_row = false
            if first_data_row then
                first_data_row = false
                header_map = build_conflict_header_map(fields)
                if header_map then
                    skip_row = true
                end
            end

            if not skip_row then
                local map = header_map
                if not map then
                    if normalize_hex_id(fields[2]) and fields[3] ~= nil then
                        map = {
                            vid = 1,
                            exe = 3,
                            troubleshooting_url = 4,
                        }
                    else
                        map = {
                            vid = 1,
                            exe = 2,
                            troubleshooting_url = 3,
                        }
                    end
                end
                local vid = normalize_hex_id(fields[map.vid])
                local processes = split_process_list(fields[map.exe])
                local troubleshooting_url = map.troubleshooting_url and fields[map.troubleshooting_url] or nil
                add_conflict_rule(vid, processes, troubleshooting_url)
            end
        end
    end
    f:close()

    local count = 0
    for _ in pairs(conflict_rules) do
        count = count + 1
    end
    if count > 0 then
        ext.log("Loaded OpenRGB conflict rules: " .. tostring(count))
    end
end

local function write_json(path, value)
    local raw = next(value) and ext.json_encode(value) or "[]"
    local file = assert(io.open(path, "wb"))
    local written, err = file:write(raw)
    local closed, close_error = file:close()
    assert(written and closed, err or close_error)
end

local function save_disabled_devices()
    local keys = {}
    for key in pairs(disabled_devices) do keys[#keys + 1] = key end
    table.sort(keys)
    local list = {}
    for i, key in ipairs(keys) do
        local record = disabled_devices[key]
        list[i] = record == true and key or record
    end
    write_json(ext.data_dir .. "/" .. DISABLED_FILE, list)
end

local function write_controller_policy()
    policy_revision = policy_revision + 1
    local revision = tostring(os.time()) .. "-" .. tostring(policy_revision)
    local keys = {}
    for key in pairs(disabled_devices) do keys[#keys + 1] = key end
    table.sort(keys)
    -- An empty Lua table would otherwise serialize as a JSON object.
    if #keys == 0 then
        local file = assert(io.open(POLICY_FILE, "wb"))
        local written, err = file:write('{"revision":' .. ext.json_encode(revision) .. ',"disabled":[]}')
        local closed, close_error = file:close()
        assert(written and closed, err or close_error)
    else
        write_json(POLICY_FILE, { revision = revision, disabled = keys })
    end
    return revision
end

local function wait_for_controller_policy(revision)
    for _ = 1, RESCAN_TIMEOUT_MS / 100 do
        local file = io.open(POLICY_FILE .. ".applied", "rb")
        if file then
            local applied = file:read("*a")
            file:close()
            if applied == revision then return true end
        end
        ext.sleep(100)
    end
    return false
end

-------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------

local function send_packet(packet)
    if not conn then return false end
    local ok, err = pcall(tcp.write_all, conn, packet)
    if not ok then
        ext.error("TCP write failed: " .. tostring(err))
        return false
    end
    return true
end

local function recv_header()
    if not conn then return nil end
    local ok, data = pcall(tcp.read_exact, conn, 16, RECV_TIMEOUT_MS)
    if not ok then return nil end
    return proto.parse_header(data)
end

local function recv_body(size)
    if not conn then return nil end
    if size == 0 then return "" end
    local ok, data = pcall(tcp.read_exact, conn, size, RECV_TIMEOUT_MS)
    if not ok then return nil end
    return data
end

local function send_and_recv(packet, expected_pkt_id, expected_dev_idx)
    if not send_packet(packet) then return nil, nil end

    -- OpenRGB may send async notifications (e.g. DEVICE_LIST_UPDATED) while
    -- we are waiting for a command reply. Keep consuming until we see the
    -- expected response, or give up after a bounded number of packets.
    for _ = 1, 512 do
        local header = recv_header()
        if not header then return nil, nil end
        local body = recv_body(header.pkt_size)
        if body == nil then return nil, nil end

        if header.pkt_id == proto.DEVICE_LIST_UPDATED then
            pending_device_list_update = true
            ext.log("OpenRGB device list update notification received")
        elseif (expected_pkt_id == nil or header.pkt_id == expected_pkt_id)
            and (expected_dev_idx == nil or header.dev_idx == expected_dev_idx)
        then
            return header, body
        else
            ext.warn(
                "Unexpected OpenRGB packet while waiting for response: pkt_id="
                    .. tostring(header.pkt_id)
                    .. ", dev_idx="
                    .. tostring(header.dev_idx)
            )
        end
    end

    ext.warn("OpenRGB response wait exceeded packet limit")
    return nil, nil
end

-------------------------------------------------------------------
-- Process management
-------------------------------------------------------------------

local function launch_openrgb()
    os.remove(POLICY_FILE .. ".applied")
    local exe_path = RESOURCE_DIR .. "/OpenRGB/OpenRGB.exe"
    local work_dir = RESOURCE_DIR .. "/OpenRGB"

    ext.log("Launching OpenRGB: " .. exe_path)
    local ok, handle = pcall(ext.spawn_process, exe_path, {
        "--server",
        "--noautoconnect",
        "--skydimo-controller-policy", POLICY_FILE,
        "--server-host", OPENRGB_HOST,
        "--server-port", tostring(OPENRGB_PORT),
    }, {
        hidden = true,
        working_dir = work_dir,
    })

    if not ok then
        ext.error("Failed to launch OpenRGB: " .. tostring(handle))
        return false
    end

    openrgb_process = handle
    ext.log("OpenRGB process spawned (handle=" .. tostring(handle) .. ")")
    return true
end

local function is_openrgb_alive()
    if not openrgb_process then return false end
    local ok, alive = pcall(ext.is_process_alive, openrgb_process)
    return ok and alive
end

local function kill_openrgb()
    if openrgb_process then
        ext.log("Killing OpenRGB process")
        pcall(ext.kill_process, openrgb_process)
        openrgb_process = nil
    end
end

local function wait_for_openrgb_server(max_attempts, delay_ms)
    max_attempts = max_attempts or 30
    delay_ms = delay_ms or 1000

    notify_persistent_i18n("openrgb-startup", "notifications.waitingStartup")

    for attempt = 1, max_attempts do
        -- Check if the process is still alive
        if not is_openrgb_alive() then
            ext.dismiss_persistent("openrgb-startup")
            ext.error("OpenRGB process died before server became available")
            return false
        end

        -- Try to connect
        local ok, handle = pcall(tcp.connect, {
            host = OPENRGB_HOST,
            port = OPENRGB_PORT,
            connect_timeout_ms = 500,
            no_delay = true,
        })
        if ok then
            -- Server is accepting connections, close this test connection
            pcall(tcp.close, handle)
            ext.dismiss_persistent("openrgb-startup")
            ext.log("OpenRGB server ready after " .. attempt .. " attempt(s)")
            return true
        end

        -- Update notification with elapsed time
        local elapsed_s = attempt
        notify_persistent_i18n("openrgb-startup", "notifications.waitingStartupElapsed", {
            elapsed = elapsed_s,
        })

        ext.sleep(delay_ms)
    end

    ext.dismiss_persistent("openrgb-startup")
    ext.warn("OpenRGB server did not become available after " .. max_attempts .. " attempts")
    return false
end

-------------------------------------------------------------------
-- Connection & negotiation
-------------------------------------------------------------------

local function negotiate_protocol()
    local pkt = proto.build_request_protocol_version(PROTOCOL_VERSION)
    local header, body = send_and_recv(pkt, proto.REQUEST_PROTOCOL_VERSION, 0)
    if not header or not body then
        -- Old servers (protocol v0) may not reply to protocol negotiation.
        -- Fall back so we can still attempt controller data requests.
        ext.warn("Protocol negotiation failed, fallback to protocol v0")
        server_protocol = 0
        return true
    end

    local server_max_protocol = proto.unpack_u32(body, 1) or 0
    -- Request/parse using the highest protocol both sides support.
    server_protocol = math.min(server_max_protocol, PROTOCOL_VERSION)

    ext.log(
        "OpenRGB server protocol version: "
            .. tostring(server_max_protocol)
            .. ", using: "
            .. tostring(server_protocol)
    )
    return true
end

local function set_client_name()
    local pkt = proto.build_set_client_name(CLIENT_NAME)
    send_packet(pkt)
    -- SET_CLIENT_NAME has no response
end

local function get_controller_count()
    local pkt = proto.build_request_controller_count()
    local header, body = send_and_recv(pkt, proto.REQUEST_CONTROLLER_COUNT, 0)
    if not header or not body or #body < 4 then
        error("Could not read the OpenRGB controller count")
    end
    return proto.unpack_u32(body, 1)
end

local function get_controller_data(dev_idx)
    local pkt = proto.build_request_controller_data(dev_idx, server_protocol)
    local header, body = send_and_recv(pkt, proto.REQUEST_CONTROLLER_DATA, dev_idx)
    if not header or not body then return nil end
    local ok, result = pcall(proto.parse_controller_data, body, server_protocol)
    if not ok then
        ext.warn("Failed to parse controller data for device " .. dev_idx .. ": " .. tostring(result))
        return nil
    end
    return result
end

--- Establish TCP connection, negotiate protocol, and sync devices.
local function connect_and_sync()
    notify_persistent_i18n("openrgb-connect", "notifications.connecting", {
        host = OPENRGB_HOST,
        port = OPENRGB_PORT,
    })

    local ok, result = pcall(tcp.connect, {
        host = OPENRGB_HOST,
        port = OPENRGB_PORT,
        connect_timeout_ms = CONNECT_TIMEOUT_MS,
        read_timeout_ms = RECV_TIMEOUT_MS,
        write_timeout_ms = RECV_TIMEOUT_MS,
        no_delay = true,
    })
    ext.dismiss_persistent("openrgb-connect")

    if not ok then
        notify_i18n("notifications.serverUnavailable", "warning", {
            host = OPENRGB_HOST,
            port = OPENRGB_PORT,
        })
        return false
    end

    conn = result
    ext.log("Connected to OpenRGB at " .. OPENRGB_HOST .. ":" .. OPENRGB_PORT)

    -- Negotiate protocol
    if not negotiate_protocol() then
        notify_i18n("notifications.protocolNegotiationFailed", "error")
        disconnect()
        return false
    end

    -- Set client name
    set_client_name()

    -- Sync devices
    local sync_ok, sync_err = pcall(sync_devices)
    if not sync_ok then
        notify_i18n("notifications.deviceSyncFailed", "error", {
            error = tostring(sync_err),
        })
        disconnect()
        return false
    end

    pcall(send_connection_status)
    return true
end

local function make_controller_port(dev_idx, info)
    local identifier = info.serial
    if not identifier or identifier == "" then
        identifier = info.location
    end
    if not identifier or identifier == "" then
        identifier = "dev" .. dev_idx
    end
    return "openrgb://" .. OPENRGB_HOST .. ":" .. OPENRGB_PORT .. "/" .. identifier
end

local function make_device_identity(info)
    local vendor = tostring(info.vendor or "")
    local name   = tostring(info.name or "")
    local serial = tostring(info.serial or "")
    local identity = vendor .. "|" .. name .. "|" .. serial
    if serial == "" and info.location and info.location ~= "" then
        local location = info.location
        -- Windows can report another HID collection on the same USB interface.
        local interface, instance = location:lower():match(
            "(vid_%x%x%x%x&pid_%x%x%x%x&mi_%x%x)&col%x%x#([^#]+)#"
        )
        local parent = instance and instance:match("^(.*)&%x%x%x%x$")
        if parent then
            location = interface .. "#" .. parent
        end
        return identity .. "|" .. location, identity
    end
    return identity
end

local function disabled_key(info)
    local identity, legacy = make_device_identity(info)
    if disabled_devices[identity] then return identity end
    local raw_location_key = legacy and legacy .. "|" .. info.location
    if raw_location_key and disabled_devices[raw_location_key] then return raw_location_key end
    if legacy and disabled_devices[legacy] then return legacy end
end

local function update_device_mode(dev_idx, disabled)
    -- SDK v5 indices can change during enumeration. Wait for the next sync.
    if not disabled and not pending_device_list_update then
        send_packet(proto.build_set_custom_mode(dev_idx))
    end
end

local function strip_protocol_prefix(location)
    -- OpenRGB controllers prepend protocol prefixes like "HID: ", "USB: ", "I2C: "
    return location:match("^%a+:%s*(.+)") or location
end

local function make_device_path(dev_idx, info)
    if info.location ~= nil then
        local location = tostring(info.location)
        if location ~= "" then
            return strip_protocol_prefix(location)
        end
    end

    if info.serial ~= nil then
        local serial = tostring(info.serial)
        if serial ~= "" then
            return serial
        end
    end

    return "openrgb-device://" .. OPENRGB_HOST .. ":" .. OPENRGB_PORT .. "/dev/" .. tostring(dev_idx)
end

local function extract_device_vid(device_path)
    local path = tostring(device_path or ""):lower()
    return path:match("vid_?([0-9a-f][0-9a-f][0-9a-f][0-9a-f])")
        or path:match("ven_?([0-9a-f][0-9a-f][0-9a-f][0-9a-f])")
end

local function conflict_rule_for_device_path(device_path)
    local vid = extract_device_vid(device_path)
    if not vid then
        return nil
    end
    return conflict_rules[vid]
end

local function register_device(dev_idx, info)
    local controller_port = make_controller_port(dev_idx, info)
    local device_path = make_device_path(dev_idx, info)
    local conflict_rule = conflict_rule_for_device_path(device_path)

    local identity = disabled_key(info)
    if identity then
        devices[controller_port] = {
            dev_idx = dev_idx,
            info = info,
            device_path = device_path,
            disabled = true,
        }
        ext.log("Skipping disabled device: " .. (info.name or "unknown") .. " [" .. identity .. "]")
        return
    end

    -- Build outputs from zones
    local outputs = {}
    for i, zone in ipairs(info.zones) do
        local output_type = "linear"
        if zone.zone_type == 0 then
            output_type = "single"
        elseif zone.zone_type == 2 then
            output_type = "matrix"
        end

        local leds_min = tonumber(zone.leds_min) or tonumber(zone.leds_count) or 0
        local leds_max = tonumber(zone.leds_max) or tonumber(zone.leds_count) or leds_min
        if leds_max < leds_min then
            leds_max = leds_min
        end
        local editable = leds_max > leds_min

        local matrix = nil
        if output_type == "matrix"
            and zone.matrix_width
            and zone.matrix_height
            and zone.matrix_width > 0
            and zone.matrix_height > 0
            and zone.matrix_map
        then
            matrix = {
                width = zone.matrix_width,
                height = zone.matrix_height,
                map = zone.matrix_map,
            }
        end

        local output_entry = {
            id       = "zone" .. (i - 1),
            name     = zone.name,
            output_type = output_type,
            matrix = matrix,
            editable = editable,
            min_total_leds = leds_min,
            max_total_leds = leds_max,
        }
        -- For editable zones, only pass leds_count when > 0;
        -- when 0, let core auto-assign half of max_total_leds.
        if not editable or (zone.leds_count and zone.leds_count > 0) then
            output_entry.leds_count = zone.leds_count
        end
        outputs[#outputs + 1] = output_entry
    end

    -- If no zones parsed, create a single default output
    if #outputs == 0 and info.num_leds > 0 then
        outputs[1] = {
            id       = "default",
            name     = "All LEDs",
            output_type = "linear",
            leds_count  = info.num_leds,
            editable = false,
            min_total_leds = info.num_leds,
            max_total_leds = info.num_leds,
        }
    end

    local device_info = {
        controller_port = controller_port,
        device_path = device_path,
        controller_id = "extension.openrgb_bridge",
        manufacturer = info.vendor or "OpenRGB",
        model       = info.name or "OpenRGB Device",
        serial_id   = info.serial or "",
        description = info.description or "",
        device_type = info.device_type or "light",
        conflicting_processes = conflict_rule and conflict_rule.processes or nil,
        troubleshooting_url = conflict_rule and conflict_rule.troubleshooting_url or nil,
        outputs     = outputs,
    }

    ext.register_device(device_info)

    devices[controller_port] = {
        dev_idx = dev_idx,
        info    = info,
        device_path = device_path,
    }
    registered_ports[#registered_ports + 1] = controller_port

    ext.log("Registered device: " .. (info.name or "unknown") .. " (" .. controller_port .. ") -> " .. device_path)
end

local function recalc_device_num_leds(info)
    if not info or not info.zones then
        return
    end
    local total = 0
    for _, zone in ipairs(info.zones) do
        total = total + (tonumber(zone.leds_count) or 0)
    end
    info.num_leds = total
end

local function resize_zone_if_needed(device, zone_idx, desired_leds)
    local zones = device.info and device.info.zones
    if not zones then
        return 0
    end
    local zone = zones[zone_idx + 1]
    if not zone then
        return 0
    end

    local min_leds = tonumber(zone.leds_min) or tonumber(zone.leds_count) or 0
    local max_leds = tonumber(zone.leds_max) or tonumber(zone.leds_count) or desired_leds
    if max_leds < min_leds then
        max_leds = min_leds
    end

    local target = desired_leds
    if target < min_leds then
        ext.warn(
            "Requested zone size below minimum for dev="
                .. tostring(device.dev_idx)
                .. " zone="
                .. tostring(zone_idx)
                .. ": requested="
                .. tostring(target)
                .. ", min="
                .. tostring(min_leds)
        )
        target = min_leds
    elseif target > max_leds then
        ext.warn(
            "Requested zone size above maximum for dev="
                .. tostring(device.dev_idx)
                .. " zone="
                .. tostring(zone_idx)
                .. ": requested="
                .. tostring(target)
                .. ", max="
                .. tostring(max_leds)
        )
        target = max_leds
    end

    local current = tonumber(zone.leds_count) or 0
    if current == target then
        return current
    end

    local pkt = proto.build_resize_zone(device.dev_idx, zone_idx, target)
    if not send_packet(pkt) then
        ext.warn(
            "Failed to resize OpenRGB zone for dev="
                .. tostring(device.dev_idx)
                .. " zone="
                .. tostring(zone_idx)
                .. " target="
                .. tostring(target)
        )
        return current
    end

    zone.leds_count = target
    recalc_device_num_leds(device.info)
    ext.log(
        "Resized OpenRGB zone dev="
            .. tostring(device.dev_idx)
            .. " zone="
            .. tostring(zone_idx)
            .. " -> "
            .. tostring(target)
    )
    return target
end

local function same_matrix_map(a, b)
    if a == nil and b == nil then
        return true
    end
    if a == nil or b == nil then
        return false
    end
    if #a ~= #b then
        return false
    end
    for i = 1, #a do
        if a[i] ~= b[i] then
            return false
        end
    end
    return true
end

local function same_device_layout(lhs, rhs)
    local lhs_zones = lhs and lhs.zones or {}
    local rhs_zones = rhs and rhs.zones or {}
    if #lhs_zones ~= #rhs_zones then
        return false
    end

    for i = 1, #lhs_zones do
        local a = lhs_zones[i]
        local b = rhs_zones[i]
        if (a.zone_type or -1) ~= (b.zone_type or -1) then
            return false
        end
        if (a.leds_count or 0) ~= (b.leds_count or 0) then
            return false
        end
        if (a.name or "") ~= (b.name or "") then
            return false
        end
        if (a.matrix_width or 0) ~= (b.matrix_width or 0) then
            return false
        end
        if (a.matrix_height or 0) ~= (b.matrix_height or 0) then
            return false
        end
        if not same_matrix_map(a.matrix_map, b.matrix_map) then
            return false
        end
    end

    return (lhs.num_leds or 0) == (rhs.num_leds or 0)
end

local function remove_registered_device(controller_port)
    local entry = devices[controller_port]
    if not entry then return end
    devices[controller_port] = nil
    if not entry.disabled then
        pcall(ext.remove_extension_device, controller_port)
    end
    for idx, p in ipairs(registered_ports) do
        if p == controller_port then
            table.remove(registered_ports, idx)
            break
        end
    end
end

local function unregister_all_devices()
    local ports = {}
    for i, port in ipairs(registered_ports) do
        ports[i] = port
    end
    for _, port in ipairs(ports) do
        remove_registered_device(port)
    end
    devices = {}
    registered_ports = {}
end

-------------------------------------------------------------------
-- Page communication
-------------------------------------------------------------------

local ZONE_TYPE_NAMES = { [0] = "single", [1] = "linear", [2] = "matrix" }

local function send_connection_status()
    pcall(ext.page_emit, {
        type = "connection_status",
        connected = conn ~= nil,
    })
end

local function send_devices_snapshot()
    local device_list = {}
    local visible_disabled = {}
    for port, entry in pairs(devices) do
        local info = entry.info or {}
        local key = disabled_key(info)
        if key then visible_disabled[key] = true end
        local zones = {}
        for _, z in ipairs(info.zones or {}) do
            zones[#zones + 1] = {
                name = z.name or "",
                zone_type = ZONE_TYPE_NAMES[z.zone_type] or "unknown",
                zone_type_id = z.zone_type,
                leds_count = z.leds_count or 0,
                leds_min = z.leds_min or 0,
                leds_max = z.leds_max or 0,
                matrix_width = z.matrix_width,
                matrix_height = z.matrix_height,
            }
        end
        device_list[#device_list + 1] = {
            controller_port = port,
            device_path = entry.device_path or "",
            dev_idx = entry.dev_idx or -1,
            name = info.name or "Unknown",
            vendor = info.vendor or "",
            description = info.description or "",
            serial = info.serial or "",
            location = info.location or "",
            device_type = info.device_type or "unknown",
            device_type_id = info.device_type_id or -1,
            num_leds = info.num_leds or 0,
            zones = zones,
            disabled = entry.disabled == true,
            registered = not entry.disabled,
        }
    end

    -- Released devices are absent from OpenRGB. Keep their individual switch
    -- available by showing the saved description.
    for key, record in pairs(disabled_devices) do
        if not visible_disabled[key] then
            local vendor, name = key:match("^([^|]*)|([^|]*)|")
            local row = record == true and {
                name = name or key, vendor = vendor or "", device_type = "unknown",
                device_type_id = -1, num_leds = 0, zones = {},
            } or record
            local saved = {}
            for field, value in pairs(row) do saved[field] = value end
            saved.controller_port = "openrgb-disabled://" .. key
            saved.dev_idx = -1
            saved.disabled = true
            saved.registered = false
            device_list[#device_list + 1] = saved
        end
    end

    table.sort(device_list, function(a, b)
        if a.dev_idx ~= b.dev_idx then return a.dev_idx < b.dev_idx end
        return a.controller_port < b.controller_port
    end)

    ext.page_emit({
        type = "devices_snapshot",
        devices = device_list,
    })
end

-------------------------------------------------------------------
-- Sync device list
-------------------------------------------------------------------

sync_devices = function(allow_follow_up, prune_missing, silent)
    if prune_missing == nil then
        prune_missing = true
    end
    if silent ~= true then
        notify_persistent_i18n("openrgb-sync", "notifications.syncingDevices")
    end
    pending_device_list_update = false

    local count = get_controller_count()
    ext.log("OpenRGB reports " .. count .. " controller(s)")

    local fetched = {}       -- controller_port -> { dev_idx, info }
    local fetched_order = {} -- stable order
    local failures = 0

    for i = 0, count - 1 do
        local info = get_controller_data(i)
        if info then
            local controller_port = make_controller_port(i, info)
            if not fetched[controller_port] then
                fetched_order[#fetched_order + 1] = controller_port
            else
                ext.warn("Duplicate OpenRGB identity detected for " .. controller_port .. ", keeping latest entry")
            end
            fetched[controller_port] = {
                dev_idx = i,
                info = info,
            }
        else
            failures = failures + 1
        end
    end

    local synced = 0
    local discovered_ports = {}
    for _, controller_port in ipairs(fetched_order) do
        local entry = fetched[controller_port]
        discovered_ports[controller_port] = true

        local disabled = disabled_key(entry.info) ~= nil
        update_device_mode(entry.dev_idx, disabled)

        local existing = devices[controller_port]
        if not existing or (existing.disabled == true) ~= disabled
            or not same_device_layout(existing.info, entry.info)
        then
            remove_registered_device(controller_port)
            register_device(entry.dev_idx, entry.info)
        else
            existing.dev_idx = entry.dev_idx
            existing.info = entry.info
            existing.device_path = make_device_path(entry.dev_idx, entry.info)
        end
        synced = synced + 1
    end

    local removed = 0
    if failures == 0 then
        local stale = {}
        for controller_port in pairs(devices) do
            if not discovered_ports[controller_port] then
                stale[#stale + 1] = controller_port
            end
        end

        if prune_missing then
            -- Only prune stale devices if all controller data requests succeeded.
            for _, controller_port in ipairs(stale) do
                remove_registered_device(controller_port)
                removed = removed + 1
            end
        elseif #stale > 0 then
            ext.log(
                "OpenRGB sync deferred stale prune (" .. tostring(#stale) .. " device(s))"
            )
        end
    else
        ext.warn(
            "OpenRGB sync partial failure (" .. failures .. " controller(s) failed), keeping existing unmatched devices"
        )
    end

    local result = {
        count = count,
        synced = synced,
        removed = removed,
        failures = failures,
    }

    -- If we received DEVICE_LIST_UPDATED during sync, perform one additional
    -- sync pass to converge on the latest server state.
    if allow_follow_up ~= false and pending_device_list_update then
        pending_device_list_update = false
        ext.log("Re-sync requested by OpenRGB device-list update")
        local ok, follow_up_result = pcall(sync_devices, false, prune_missing, true)
        if not ok then
            ext.warn("OpenRGB follow-up sync failed: " .. tostring(follow_up_result))
        elseif type(follow_up_result) == "table" then
            result = follow_up_result
        end
    end

    if silent ~= true then
        ext.dismiss_persistent("openrgb-sync")
    end
    local level = result.synced > 0 and "success" or "warning"
    local summary_key = "notifications.syncSummary"
    if result.removed > 0 and result.failures > 0 then
        summary_key = "notifications.syncSummaryRemovedFailures"
    elseif result.removed > 0 then
        summary_key = "notifications.syncSummaryRemoved"
    elseif result.failures > 0 then
        summary_key = "notifications.syncSummaryFailures"
    end
    if silent ~= true then
        notify_i18n(summary_key, level, result)
    end

    pcall(send_devices_snapshot)

    return result
end

-------------------------------------------------------------------
-- Disconnect
-------------------------------------------------------------------

disconnect = function()
    if conn then
        pcall(tcp.close, conn)
        conn = nil
    end
    unregister_all_devices()
    server_protocol = 0
    pending_device_list_update = false
    pcall(send_connection_status)
end

-------------------------------------------------------------------
-- Rescan
-------------------------------------------------------------------

-- The managed server acknowledges after detection and controller cleanup are done.
local function request_rescan_and_sync()
    notify_persistent_i18n("openrgb-rescan", "notifications.rescanningHardware")
    local ok, result = pcall(function()
        local revision = write_controller_policy()
        if not send_packet(proto.build_request_rescan_devices()) then
            notify_i18n("notifications.rescanRequestFailed", "error")
            return false
        end
        if not wait_for_controller_policy(revision) then
            notify_i18n("notifications.rescanStillInProgress", "warning")
            return false
        end
        sync_devices()
        return true
    end)
    ext.dismiss_persistent("openrgb-rescan")
    if not ok then error(result) end
    return result
end

-------------------------------------------------------------------
-- Extension callbacks
-------------------------------------------------------------------

local P = {}

function P.on_start()
    load_disabled_devices()
    load_conflict_rules()
    ext.log("OpenRGB Bridge extension starting")

    -- Launch only after the persisted exclusion policy is available.
    local revision = write_controller_policy()
    if not launch_openrgb() then
        notify_i18n("notifications.launchFailed", "error")
        return
    end

    -- Wait for the server to become available
    if not wait_for_openrgb_server(30, 1000) then
        notify_i18n("notifications.serverStartFailed", "error")
        kill_openrgb()
        return
    end

    if not wait_for_controller_policy(revision) then
        notify_i18n("notifications.rescanStillInProgress", "warning")
    end

    -- Connect and sync devices
    if not connect_and_sync() then
        ext.warn("Initial connection failed, will retry on scan")
    end
end

function P.on_stop()
    ext.log("OpenRGB Bridge extension stopping")
    disconnect()
    kill_openrgb()
end

function P.on_scan_devices()
    -- Ensure the OpenRGB process is alive; restart if it died
    if openrgb_process and not is_openrgb_alive() then
        ext.warn("OpenRGB process died, restarting...")
        disconnect()
        openrgb_process = nil

        local revision = write_controller_policy()
        if not launch_openrgb() then
            notify_i18n("notifications.relaunchFailed", "error")
            return
        end
        if not wait_for_openrgb_server(30, 1000) then
            notify_i18n("notifications.serverRestartFailed", "error")
            kill_openrgb()
            return
        end
        if not wait_for_controller_policy(revision) then
            notify_i18n("notifications.rescanStillInProgress", "warning")
        end
    end

    if conn then
        -- Already connected: trigger OpenRGB hardware rescan
        local ok, err = pcall(request_rescan_and_sync)
        if not ok then
            ext.warn("Rescan failed: " .. tostring(err))
            notify_i18n("notifications.rescanReconnect", "warning")
            disconnect()
            -- Fall through to reconnect below
        else
            return
        end
    end

    -- Not connected: establish connection and sync
    connect_and_sync()
end

function P.on_devices_changed(_devices)
    -- No action needed for now
end

function P.on_device_frame(port, outputs)
    local device = devices[port]
    if not device or device.disabled or not conn or pending_device_list_update then return end

    local dev_idx = device.dev_idx

    -- Collect ALL LED colors across all outputs/zones into a single flat array
    -- OpenRGB UpdateLEDs works on the whole device, not per-zone
    local all_colors = {}
    if device.info.zones and #device.info.zones > 0 then
        local zone_index = 0
        for _, zone in ipairs(device.info.zones) do
            local zone_id = "zone" .. zone_index
            local zone_colors = outputs[zone_id]
            local target_leds = tonumber(zone.leds_count) or 0

            if zone_colors then
                local incoming_leds = math.floor(#zone_colors / 3)
                if incoming_leds ~= target_leds then
                    target_leds = resize_zone_if_needed(device, zone_index, incoming_leds)
                end
            end

            if zone_colors then
                -- zone_colors is flat: r,g,b,r,g,b,...
                -- Keep payload length aligned to current zone size.
                local expected_values = target_leds * 3
                local copy_values = math.min(#zone_colors, expected_values)
                for j = 1, copy_values do
                    all_colors[#all_colors + 1] = zone_colors[j]
                end
                for _ = copy_values + 1, expected_values do
                    all_colors[#all_colors + 1] = 0
                end
            else
                -- Fill with black for missing zone payload.
                for _ = 1, target_leds * 3 do
                    all_colors[#all_colors + 1] = 0
                end
            end
            zone_index = zone_index + 1
        end
    else
        -- Fallback for controllers that expose no zones: use "default" output.
        local default_colors = outputs["default"]
        if default_colors then
            for j = 1, #default_colors do
                all_colors[#all_colors + 1] = default_colors[j]
            end
        elseif device.info.num_leds and device.info.num_leds > 0 then
            for _ = 1, device.info.num_leds * 3 do
                all_colors[#all_colors + 1] = 0
            end
        end
    end

    if #all_colors == 0 then return end

    local pkt = proto.build_update_leds(dev_idx, all_colors)
    if not send_packet(pkt) then
        ext.warn("Failed to send LEDs for " .. port .. ", disconnecting")
        disconnect()
    end
end

function P.on_page_message(msg)
    if type(msg) ~= "table" then return end

    local msg_type = msg.type

    if msg_type == "bootstrap" then
        send_devices_snapshot()
        send_connection_status()

    elseif msg_type == "toggle_device" then
        local port = msg.controller_port
        if type(port) ~= "string" then return end

        local entry = devices[port]
        local saved_key = entry and disabled_key(entry.info) or port:match("^openrgb%-disabled://(.+)$")
        if not entry and not (saved_key and disabled_devices[saved_key]) then return end
        local disabled = msg.disabled
        if type(disabled) ~= "boolean" then disabled = not saved_key end
        if disabled == (saved_key ~= nil) then return end

        local key = saved_key or make_device_identity(entry.info)
        local previous = disabled_devices[key]
        if disabled then
            local info = entry.info
            local zones = {}
            for _, zone in ipairs(info.zones or {}) do
                zones[#zones + 1] = {
                    name = zone.name,
                    zone_type = ZONE_TYPE_NAMES[zone.zone_type] or "unknown",
                    zone_type_id = zone.zone_type,
                    leds_count = zone.leds_count,
                    leds_min = zone.leds_min,
                    leds_max = zone.leds_max,
                    matrix_width = zone.matrix_width,
                    matrix_height = zone.matrix_height,
                }
            end
            disabled_devices[key] = {
                identity = key,
                name = info.name,
                vendor = info.vendor,
                description = info.description,
                serial = info.serial,
                location = info.location,
                device_type = info.device_type,
                device_type_id = info.device_type_id,
                num_leds = info.num_leds,
                zones = zones,
            }
        else
            disabled_devices[key] = nil
        end
        local saved, save_error = pcall(save_disabled_devices)
        if not saved then
            disabled_devices[key] = previous
            ext.error("Could not save the OpenRGB device preference: " .. tostring(save_error))
            return
        end

        if disabled then
            remove_registered_device(port)
            entry.disabled = true
            devices[port] = entry
        end

        local ok, err = pcall(request_rescan_and_sync)
        if not ok then
            ext.warn("Could not apply the OpenRGB controller policy: " .. tostring(err))
            notify_i18n("notifications.rescanSyncFailed", "error")
        end
        send_devices_snapshot()

    elseif msg_type == "rescan" then
        local ok, err = pcall(request_rescan_and_sync)
        if not ok then
            ext.warn("Page-requested rescan failed: " .. tostring(err))
        end
    end
end

return P
