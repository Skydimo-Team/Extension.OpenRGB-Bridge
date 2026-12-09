local M = {}
local disabled = {}
local results_path = ext.data_dir .. "/SkydimoProbes.json"
local policy_path = ext.data_dir .. "/SkydimoProbePolicy.json"
local disabled_path = ext.data_dir .. "/disabled_devices.json"

local function read_file(path)
    local file, err, errno = io.open(path, "rb")
    if not file then
        if errno == 2 then return nil end
        error(err)
    end
    local raw, read_err = file:read("*a")
    file:close()
    return assert(raw, read_err)
end

local function write_file(path, contents)
    local file = assert(io.open(path, "wb"))
    local written, err = file:write(contents)
    local closed, close_err = file:close()
    assert(written and closed, err or close_err)
end

local function read_json(path)
    local raw = read_file(path)
    if raw then return ext.json_decode(raw) end
end

local function legacy_identity(info)
    return (info.vendor or "") .. "|" .. (info.name or "") .. "|" .. (info.serial or "")
end

local function device_identity(info)
    return ext.json_encode({ info.vendor or "", info.name or "", info.serial or "", info.location or "" })
end

function M.load()
    disabled = {}
    for _, record in ipairs(read_json(disabled_path) or {}) do
        if type(record) == "string" then
            disabled[record] = { identity = record }
        elseif type(record) == "table" and type(record.identity) == "string" then
            disabled[record.identity] = record
        end
    end
end

function M.records()
    return disabled
end

function M.disabled_identity(info)
    local identity = device_identity(info)
    if disabled[identity] then return identity end
    identity = legacy_identity(info)
    if disabled[identity] then return identity end
end

local function persist()
    local records = {}
    for _, record in pairs(disabled) do records[#records + 1] = record end
    table.sort(records, function(a, b) return a.identity < b.identity end)
    write_file(disabled_path, #records == 0 and "[]" or ext.json_encode(records))
end

function M.read_probe_results()
    local results = read_json(results_path)
    if not results or not results.complete then return nil end
    assert(results.valid, "OpenRGB rejected the device isolation policy")
    return results.devices
end

local function probe_for(info, probes)
    local identity = device_identity(info)
    local groups, matched = {}, nil
    for _, probe in ipairs(probes or {}) do
        local observed = device_identity(probe)
        local group = groups[probe.key] or {}
        group[#group + 1] = observed
        groups[probe.key] = group
        if observed == identity then
            if matched then return nil end
            matched = probe.key
        end
    end
    if matched then return matched, groups[matched] end
end

function M.hardware_excluded(record)
    if not record.probe or not disabled[record.identity] then return false end
    for _, controller in ipairs(record.probe_members or {}) do
        if not disabled[controller] then return false end
    end
    return true
end

function M.set_disabled(port, info, value)
    local identity = info and (M.disabled_identity(info) or device_identity(info))
        or port:match("^openrgb%-disabled://(.+)$")
    if not identity or (not info and not disabled[identity]) then return false end
    local previous = disabled[identity]
    if (previous ~= nil) == value then return false end

    local record = previous
    if value then
        local probe, members = probe_for(info, M.read_probe_results())
        record = { identity = identity, info = info, probe = probe, probe_members = members }
    end
    local was_excluded = M.hardware_excluded(record)
    if value then
        disabled[identity] = record
    else
        disabled[identity] = nil
    end
    local ok, err = pcall(persist)
    if not ok then
        disabled[identity] = previous
        error(err)
    end
    return true, record, was_excluded ~= M.hardware_excluded(record)
end

function M.bind_legacy_disable(info, probes)
    local identity = M.disabled_identity(info)
    local record = identity and disabled[identity]
    if not record or record.probe then return false end
    local probe, members = probe_for(info, probes)
    if not probe then return false end

    local old_identity = identity
    local new_identity = device_identity(info)
    if old_identity ~= new_identity then
        local matches = 0
        for _, detected in ipairs(probes) do
            if legacy_identity(detected) == old_identity then matches = matches + 1 end
        end
        -- Do not bind an old model-level preference to an arbitrary unit.
        if matches ~= 1 then return false end
    end
    disabled[old_identity] = nil
    local bound = { identity = new_identity, info = info, probe = probe, probe_members = members }
    disabled[new_identity] = bound
    local ok, err = pcall(persist)
    if not ok then
        disabled[new_identity] = nil
        disabled[old_identity] = record
        error(err)
    end
    return M.hardware_excluded(bound)
end

function M.prepare_server()
    if not read_file(policy_path) then
        -- The bridge previously shared OpenRGB's global config. Copy it
        -- without re-encoding JSON or editing the standalone application.
        local appdata = os.getenv("APPDATA")
        local original = appdata and read_file(appdata .. "/OpenRGB/OpenRGB.json")
        write_file(ext.data_dir .. "/OpenRGB.json", original or "{}")
    end
    local excluded = {}
    for _, record in pairs(disabled) do
        if M.hardware_excluded(record) then excluded[record.probe] = true end
    end
    write_file(policy_path, ext.json_encode({ excluded = excluded }))
    M.invalidate_probe_results()
end

function M.invalidate_probe_results()
    local removed, err, errno = os.remove(results_path)
    assert(removed or errno == 2, err)
end

return M
