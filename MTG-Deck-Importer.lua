-- ============================================================
--  MTG Deck Importer for Tabletop Simulator
--  Version 2.0.0
--
--  Parses common MTG deck-list formats, resolves exact cards
--  through Scryfall, and spawns TTS-ready deck objects.
--
--  Compatible with Razormate's MTG Deck Box DFC transform
--  memo format and MTG Booster Box card object format.
-- ============================================================

local SCRIPT_VERSION = "2.0.0"
local SCRIPT_MARKER = "RAZORMATE_MTG_DECK_IMPORTER"

-- ============================================================
--  Configuration
-- ============================================================

local CONFIG = {
    debug = false,

    card = {
        backURL = "https://steamusercontent-a.akamaihd.net/ugc/1647720103762682461/35EF6E87970E2A5D6581E7D96A99F8A575B7A15F/",
        imageQuality = "large", -- small, normal, large, png, art_crop, border_crop
        cacheBustLowResolution = true,
    },

    scryfall = {
        collectionURL = "https://api.scryfall.com/cards/collection",
        batchSize = 75,                 -- Scryfall hard limit is 75.
        minimumRequestInterval = 0.13, -- One global queue; stays below 10 requests/sec.
        requestTimeoutSeconds = 30,
        maxAttempts = 4,
        retryBaseSeconds = 0.75,
        retryMaxSeconds = 8,
    },

    importer = {
        maxInputCharacters = 60000,
        maxInputLines = 2000,
        maxCopiesPerEntry = 250,
        maxTotalCards = 1000,
        maxUniqueCards = 1000,
        importTimeoutSeconds = 240,
        blankLineStartsSideboard = true,
        allowPointerSpawnFallback = true,
        cleanupPartialSpawnsOnFailure = true,
        persistDrafts = true,
    },

    spawn = {
        distanceForwardFromHand = 5,
        heightAboveAnchor = 2,
        sectionSpacing = 4,
        delayBetweenObjects = 0.08,
    },

    updater = {
        enabled = true,
        mode = "notify", -- "notify" is safest. Change to "install" for validated auto-install.
        versionURL = "https://raw.githubusercontent.com/Razormate88/MTG-Deck-Importer/refs/heads/main/MTG-Deck-Importer.ver",
        scriptURL = "https://raw.githubusercontent.com/Razormate88/MTG-Deck-Importer/refs/heads/main/MTG-Deck-Importer.lua",
        minimumScriptBytes = 5000,
        maximumScriptBytes = 500000,
        idleInstallChecks = 60,
    },

    ui = {
        backgroundURL = "https://steamusercontent-a.akamaihd.net/ugc/1647720103762682461/35EF6E87970E2A5D6581E7D96A99F8A575B7A15F/",
        panelWidth = 650,
        panelHeight = 625,
    },
}

local PLAYER_COLORS = {
    "White", "Brown", "Red", "Orange", "Yellow", "Green",
    "Teal", "Blue", "Purple", "Pink", "Grey", "Black",
}

local FETCH_SECTION_ORDER = { "main", "sideboard", "commander", "companion" }

local SECTION_LABELS = {
    main = "Main Deck",
    sideboard = "Sideboard",
    commander = "Commander",
    companion = "Companion",
    maybeboard = "Maybeboard",
}

local MESSAGE_COLORS = {
    info = { 1.0, 1.0, 0.4 },
    success = { 0.3, 1.0, 0.3 },
    warning = { 1.0, 0.65, 0.2 },
    error = { 1.0, 0.3, 0.3 },
}

-- Forward declarations for modules that reference one another.
local UIManager
local ImportManager
local isSystemBusy = function() return false end

-- ============================================================
--  Utility Helpers
-- ============================================================

local function trim(value)
    return tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function safeUpper(value)
    return string.upper(tostring(value or ""))
end

local function normalizeNewlines(value)
    return tostring(value or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
end

local function safeDecode(text)
    if not text or text == "" then return nil end
    local ok, decoded = pcall(JSON.decode, text)
    if ok then return decoded end
    return nil
end

local function safeEncode(value)
    local ok, encoded = pcall(JSON.encode, value)
    if ok then return encoded end
    return nil
end

local function deepCopy(value, seen)
    if type(value) ~= "table" then return value end

    seen = seen or {}
    if seen[value] then return seen[value] end

    local result = {}
    seen[value] = result

    for key, child in pairs(value) do
        result[deepCopy(key, seen)] = deepCopy(child, seen)
    end

    return result
end

local function tableCount(value)
    local count = 0
    for _ in pairs(value or {}) do count = count + 1 end
    return count
end

local function containsValue(list, target)
    for _, value in ipairs(list or {}) do
        if value == target then return true end
    end
    return false
end

local function clamp(value, minimum, maximum)
    return math.max(minimum, math.min(maximum, value))
end

local function firstLine(value)
    return tostring(value or ""):match("[^\r\n]+") or ""
end

local function cleanText(value)
    return normalizeNewlines(value):gsub("%z", "")
end

local function truncate(value, maximumLength)
    value = tostring(value or "")
    if #value <= maximumLength then return value end
    return value:sub(1, math.max(0, maximumLength - 3)) .. "..."
end

local function joinLimited(values, maximumItems, maximumCharacters)
    local output = {}
    local totalCharacters = 0

    for index, value in ipairs(values or {}) do
        if index > maximumItems then
            table.insert(output, "and " .. tostring(#values - maximumItems) .. " more")
            break
        end

        local text = tostring(value or "unknown")
        local projected = totalCharacters + #text + ((#output > 0) and 2 or 0)
        if projected > maximumCharacters then
            table.insert(output, "...")
            break
        end

        table.insert(output, text)
        totalCharacters = projected
    end

    return table.concat(output, ", ")
end

local function makeVector(x, y, z)
    if Vector then return Vector(x, y, z) end
    return { x = x, y = y, z = z }
end

local function vectorXYZ(value)
    if not value then return 0, 0, 0 end
    return value.x or value[1] or 0,
           value.y or value[2] or 0,
           value.z or value[3] or 0
end

local function vectorAdd(left, right)
    local lx, ly, lz = vectorXYZ(left)
    local rx, ry, rz = vectorXYZ(right)
    return makeVector(lx + rx, ly + ry, lz + rz)
end

local function vectorScale(value, scalar)
    local x, y, z = vectorXYZ(value)
    return makeVector(x * scalar, y * scalar, z * scalar)
end

local function logMessage(level, message)
    local text = "[MTG Deck Importer v" .. SCRIPT_VERSION .. "] " .. tostring(message)
    if level == "debug" and not CONFIG.debug then return end
    print(text)
end

local function broadcast(color, message, kind)
    local tint = MESSAGE_COLORS[kind or "info"] or MESSAGE_COLORS.info
    if color and color ~= "" then
        broadcastToColor(tostring(message), color, tint)
    else
        broadcastToAll(tostring(message), tint)
    end
end

local function notifyHosts(message, kind)
    local sent = false
    for _, color in ipairs(PLAYER_COLORS) do
        local player = Player[color]
        if player and player.host then
            broadcast(color, message, kind)
            sent = true
        end
    end

    if not sent then
        logMessage(kind or "info", message)
    end
end

local function safeInvoke(label, callback)
    local ok, result = pcall(callback)
    if not ok then
        logMessage("error", label .. ": " .. tostring(result))
        return false, result
    end
    return true, result
end

-- ============================================================
--  Safe Auto-Updater
--  Default behavior is notification-only. Auto-install is opt-in.
-- ============================================================

local AutoUpdater = {
    name = "Razormate's MTG Deck Importer",
    host = nil,
    pendingVersion = nil,
    checking = false,
}

function AutoUpdater:splitVersion(version)
    local parts = {}
    for number in tostring(version or ""):gmatch("(%d+)") do
        table.insert(parts, tonumber(number) or 0)
    end
    return parts
end

function AutoUpdater:isNewerVersion(remoteVersion)
    local remoteParts = self:splitVersion(remoteVersion)
    local localParts = self:splitVersion(SCRIPT_VERSION)
    local maximum = math.max(#remoteParts, #localParts)

    for index = 1, maximum do
        local remoteValue = remoteParts[index] or 0
        local localValue = localParts[index] or 0
        if remoteValue > localValue then return true end
        if remoteValue < localValue then return false end
    end

    return false
end

function AutoUpdater:validateDownloadedScript(scriptText, expectedVersion)
    if type(scriptText) ~= "string" then
        return false, "Downloaded script was not text."
    end

    if #scriptText < CONFIG.updater.minimumScriptBytes then
        return false, "Downloaded script was unexpectedly small."
    end

    if #scriptText > CONFIG.updater.maximumScriptBytes then
        return false, "Downloaded script exceeded the configured safety limit."
    end

    if not scriptText:find(SCRIPT_MARKER, 1, true) then
        return false, "Downloaded script did not contain the expected importer marker."
    end

    local expectedDeclaration = 'local SCRIPT_VERSION = "' .. tostring(expectedVersion) .. '"'
    if not scriptText:find(expectedDeclaration, 1, true) then
        return false, "Downloaded script version did not match the version manifest."
    end

    return true
end

function AutoUpdater:installWhenIdle(version, scriptText, checksRemaining)
    checksRemaining = checksRemaining or CONFIG.updater.idleInstallChecks

    if not self.host then
        logMessage("error", "Updater could not install because the host object no longer exists.")
        return
    end

    if isSystemBusy() or not self.host.resting then
        if checksRemaining <= 0 then
            notifyHosts(
                "Update " .. tostring(version) .. " was downloaded but not installed because the importer stayed busy.",
                "warning"
            )
            return
        end

        Wait.time(function()
            self:installWhenIdle(version, scriptText, checksRemaining - 1)
        end, 1)
        return
    end

    local ok, err = pcall(function()
        self.host.setLuaScript(scriptText)
    end)

    if not ok then
        notifyHosts("Failed to install importer update: " .. tostring(err), "error")
        return
    end

    notifyHosts("MTG Deck Importer updated to v" .. tostring(version) .. ". Reloading object...", "success")

    Wait.time(function()
        if self.host then self.host.reload() end
    end, 0.5)
end

function AutoUpdater:fetchAndMaybeInstall(version)
    WebRequest.get(CONFIG.updater.scriptURL, function(request)
        safeInvoke("Updater script callback", function()
            if request.is_error or tonumber(request.response_code) ~= 200 then
                notifyHosts(
                    "Could not download importer update v" .. tostring(version) .. ". HTTP " ..
                    tostring(request.response_code or 0) .. ": " .. tostring(request.error or "unknown error"),
                    "error"
                )
                return
            end

            local scriptText = request.text or ""
            local valid, validationError = self:validateDownloadedScript(scriptText, version)
            if not valid then
                notifyHosts("Importer update rejected: " .. tostring(validationError), "error")
                return
            end

            self:installWhenIdle(version, scriptText)
        end)
    end)
end

function AutoUpdater:checkForUpdate(requestingColor)
    if not CONFIG.updater.enabled or self.checking then return end
    self.checking = true

    WebRequest.get(CONFIG.updater.versionURL, function(request)
        self.checking = false

        safeInvoke("Updater version callback", function()
            if request.is_error or tonumber(request.response_code) ~= 200 then
                if requestingColor then
                    broadcast(
                        requestingColor,
                        "Update check failed. HTTP " .. tostring(request.response_code or 0) .. ": " ..
                        tostring(request.error or "unknown error"),
                        "warning"
                    )
                else
                    logMessage(
                        "warning",
                        "Update check failed (HTTP " .. tostring(request.response_code or 0) .. ")."
                    )
                end
                return
            end

            local remoteVersion = trim(firstLine(request.text))
            if remoteVersion == "" then
                logMessage("warning", "Update manifest was empty.")
                return
            end

            if not self:isNewerVersion(remoteVersion) then
                if requestingColor then
                    broadcast(requestingColor, "MTG Deck Importer v" .. SCRIPT_VERSION .. " is current.", "success")
                end
                return
            end

            self.pendingVersion = remoteVersion

            if CONFIG.updater.mode == "install" then
                notifyHosts("Validated importer update v" .. remoteVersion .. " is available; downloading...", "info")
                self:fetchAndMaybeInstall(remoteVersion)
            else
                notifyHosts(
                    "MTG Deck Importer v" .. remoteVersion .. " is available. " ..
                    "This script is configured for notification-only updates.",
                    "info"
                )
            end
        end)
    end)
end

function AutoUpdater:run(host)
    self.host = host
    if not CONFIG.updater.enabled or not host then return end

    Wait.time(function()
        self:checkForUpdate(nil)
    end, 1)
end

-- ============================================================
--  Global Request Scheduler
--  All Scryfall traffic passes through this single queue.
-- ============================================================

local RequestScheduler = {
    queue = {},
    active = false,
    activeTag = nil,
}

function RequestScheduler:enqueue(tag, label, task, onCrash)
    table.insert(self.queue, {
        tag = tag,
        label = label or "request",
        task = task,
        onCrash = onCrash,
    })
    self:pump()
end

function RequestScheduler:cancelTag(tag)
    if not tag then return end

    local retained = {}
    for _, item in ipairs(self.queue) do
        if item.tag ~= tag then
            table.insert(retained, item)
        end
    end
    self.queue = retained
end

function RequestScheduler:isBusy()
    return self.active or #self.queue > 0
end

function RequestScheduler:pump()
    if self.active or #self.queue == 0 then return end

    local item = table.remove(self.queue, 1)
    self.active = true
    self.activeTag = item.tag

    local completed = false
    local function done()
        if completed then return end
        completed = true

        Wait.time(function()
            self.active = false
            self.activeTag = nil
            self:pump()
        end, CONFIG.scryfall.minimumRequestInterval)
    end

    local ok, err = pcall(item.task, done)
    if not ok then
        logMessage("error", "Request scheduler task failed (" .. item.label .. "): " .. tostring(err))
        done()
        if item.onCrash then
            safeInvoke("Request scheduler crash callback", function()
                item.onCrash(err)
            end)
        end
    end
end

-- ============================================================
--  Scryfall HTTP Client
-- ============================================================

local ScryfallAPI = {}

function ScryfallAPI.makeHeaders()
    return {
        ["User-Agent"] = "Razormate-MTG-Deck-Importer/" .. SCRIPT_VERSION ..
            " (+https://github.com/Razormate88/MTG-Deck-Importer)",
        ["Accept"] = "application/json",
        ["Content-Type"] = "application/json",
    }
end

function ScryfallAPI.isTransientFailure(statusCode, isNetworkError)
    statusCode = tonumber(statusCode) or 0
    if isNetworkError or statusCode == 0 then return true end
    if statusCode == 408 or statusCode == 425 or statusCode == 429 then return true end
    return statusCode >= 500 and statusCode <= 599
end

function ScryfallAPI.getRetryAfter(request)
    if not request or not request.getResponseHeader then return nil end

    local ok, value = pcall(function()
        return request.getResponseHeader("Retry-After")
    end)

    if not ok then return nil end
    local seconds = tonumber(value)
    if seconds and seconds >= 0 then return seconds end
    return nil
end

function ScryfallAPI.describeFailure(request, fallback)
    local code = tonumber(request and request.response_code) or 0
    local detail = nil

    if request and request.text and request.text ~= "" then
        local decoded = safeDecode(request.text)
        if decoded and decoded.details then detail = decoded.details end
    end

    if not detail or detail == "" then
        detail = request and request.error or fallback or "Unknown request failure"
    end

    return {
        code = code,
        message = tostring(detail),
        transient = ScryfallAPI.isTransientFailure(code, request and request.is_error),
    }
end

function ScryfallAPI.requestCollection(identifiers, tag, isRelevant, callback)
    if type(identifiers) ~= "table" or #identifiers == 0 then
        callback(nil, nil, { code = 0, message = "No Scryfall identifiers were supplied.", transient = false })
        return
    end

    if #identifiers > CONFIG.scryfall.batchSize or #identifiers > 75 then
        callback(nil, nil, {
            code = 0,
            message = "A Scryfall collection request exceeded the 75-card limit.",
            transient = false,
        })
        return
    end

    local body = safeEncode({ identifiers = identifiers })
    if not body then
        callback(nil, nil, { code = 0, message = "Could not encode Scryfall request JSON.", transient = false })
        return
    end

    local function deliver(foundCards, notFound, failure)
        local ok, err = pcall(callback, foundCards, notFound, failure)
        if not ok then
            logMessage("error", "Scryfall result callback failed: " .. tostring(err))
        end
    end

    local function performAttempt(attempt)
        if isRelevant and not isRelevant() then return end

        RequestScheduler:enqueue(
            tag,
            "Scryfall collection attempt " .. tostring(attempt),
            function(done)
                if isRelevant and not isRelevant() then
                    done()
                    return
                end

                local settled = false
                local requestHandle = nil

                local function finishAttempt(request, forcedFailure)
                    if settled then return end
                    settled = true
                    done()

                    if isRelevant and not isRelevant() then return end

                    local responseCode = tonumber(request and request.response_code) or 0
                    local networkError = request and request.is_error

                    if not forcedFailure and not networkError and responseCode == 200 then
                        local parsed = safeDecode(request.text or "")
                        if parsed and type(parsed.data) == "table" then
                            deliver(parsed.data or {}, parsed.not_found or {}, nil)
                            return
                        end

                        forcedFailure = {
                            code = 200,
                            message = "Scryfall returned invalid JSON.",
                            transient = true,
                        }
                    end

                    local failure = forcedFailure or ScryfallAPI.describeFailure(request)
                    if failure.transient and attempt < CONFIG.scryfall.maxAttempts then
                        local retryAfter = ScryfallAPI.getRetryAfter(request)
                        local exponential = CONFIG.scryfall.retryBaseSeconds * (2 ^ (attempt - 1))
                        local delay = retryAfter or clamp(
                            exponential + (math.random() * 0.20),
                            CONFIG.scryfall.retryBaseSeconds,
                            CONFIG.scryfall.retryMaxSeconds
                        )

                        Wait.time(function()
                            performAttempt(attempt + 1)
                        end, delay)
                        return
                    end

                    deliver(nil, nil, failure)
                end

                local ok, err = pcall(function()
                    requestHandle = WebRequest.custom(
                        CONFIG.scryfall.collectionURL,
                        "POST",
                        true,
                        body,
                        ScryfallAPI.makeHeaders(),
                        function(request)
                            finishAttempt(request, nil)
                        end
                    )
                end)

                if not ok then
                    finishAttempt(nil, {
                        code = 0,
                        message = "WebRequest.custom failed: " .. tostring(err),
                        transient = true,
                    })
                    return
                end

                Wait.time(function()
                    if settled then return end

                    if requestHandle and requestHandle.dispose then
                        pcall(function() requestHandle.dispose() end)
                    end

                    finishAttempt(requestHandle, {
                        code = 0,
                        message = "Scryfall request timed out after " ..
                            tostring(CONFIG.scryfall.requestTimeoutSeconds) .. " seconds.",
                        transient = true,
                    })
                end, CONFIG.scryfall.requestTimeoutSeconds)
            end,
            function(err)
                if isRelevant and not isRelevant() then return end
                deliver(nil, nil, {
                    code = 0,
                    message = "Request scheduler failure: " .. tostring(err),
                    transient = false,
                })
            end
        )
    end

    performAttempt(1)
end

-- ============================================================
--  Deck List Parser
--  Supports simple, Arena, .dec, MTGO-style, and sectioned lists.
-- ============================================================

local DeckParser = {}

function DeckParser.normalizeName(name)
    local value = trim(name)
    local frontName = value:match("^(.-)%s*//%s*") or value
    return trim(frontName):lower()
end

function DeckParser.sectionFromText(value)
    local text = trim(value):lower():gsub(":%s*$", "")

    if text == "deck" or text == "main" or text == "mainboard" or
       text == "main deck" or text == "maindeck" then
        return "main"
    end

    if text == "sideboard" or text == "side board" or text == "sb" then
        return "sideboard"
    end

    if text == "commander" or text == "commanders" then
        return "commander"
    end

    if text == "companion" or text == "companions" then
        return "companion"
    end

    if text == "maybeboard" or text == "maybe board" or text == "maybe" then
        return "maybeboard"
    end

    return nil
end

function DeckParser.stripLineDecorations(line)
    line = tostring(line or ""):gsub("^\239\187\191", "")
    line = trim(line)

    -- Arena may append a foil marker.
    line = line:gsub("%s+%*F%*%s*$", "")

    -- Allow Markdown-style bullets without treating comment prefixes as cards.
    line = line:gsub("^[•]%s*", "")
    line = line:gsub("^%-%s+", "")
    line = line:gsub("^%*%s+", "")

    return trim(line)
end

function DeckParser.looksLikeMetadata(line)
    local lower = trim(line):lower()
    if lower:match("^https?://") then return true end
    if lower:match("^format%s*:") then return true end
    if lower:match("^source%s*:") then return true end
    if lower:match("^author%s*:") then return true end
    if lower:match("^created%s*:") then return true end
    if lower:match("^updated%s*:") then return true end
    return false
end

function DeckParser.parseCardLine(rawLine, allowSideboardPrefix)
    local line = DeckParser.stripLineDecorations(rawLine)
    if line == "" then return nil, "empty" end

    if allowSideboardPrefix ~= false then
        local sideboardBody = line:match("^[Ss][Bb]:%s*(.+)$")
        if sideboardBody then
            local entry, reason = DeckParser.parseCardLine(sideboardBody, false)
            if entry then entry.forcedSection = "sideboard" end
            return entry, reason
        end
    end

    local count, name, setCode, collectorNumber

    -- Arena: 4 Lightning Bolt (M10) 146
    count, name, setCode, collectorNumber = line:match(
        "^(%d+)x?%s+(.+)%s+%(([%w_%-]+)%)%s+(%S+)$"
    )
    if count and name then
        return {
            name = trim(name),
            set = safeUpper(setCode),
            collector_number = tostring(collectorNumber),
            count = tonumber(count),
        }
    end

    -- Arena without collector number: 4 Lightning Bolt (M10)
    count, name, setCode = line:match("^(%d+)x?%s+(.+)%s+%(([%w_%-]+)%)$")
    if count and name then
        return {
            name = trim(name),
            set = safeUpper(setCode),
            collector_number = nil,
            count = tonumber(count),
        }
    end

    -- .dec: 4 [M10] Lightning Bolt
    count, setCode, name = line:match("^(%d+)x?%s+%[([%w_%-]+)%]%s+(.+)$")
    if count and name then
        return {
            name = trim(name),
            set = safeUpper(setCode),
            collector_number = nil,
            count = tonumber(count),
        }
    end

    -- Simple / MTGO: 4 Lightning Bolt or 4x Lightning Bolt
    count, name = line:match("^(%d+)x?%s+(.+)$")
    if count and name then
        return {
            name = trim(name),
            set = nil,
            collector_number = nil,
            count = tonumber(count),
        }
    end

    -- Name only; one copy.
    if not DeckParser.looksLikeMetadata(line) then
        return {
            name = trim(line),
            set = nil,
            collector_number = nil,
            count = 1,
        }
    end

    return nil, "metadata"
end

function DeckParser.parse(text)
    local normalized = normalizeNewlines(text)
    local result = {
        sections = {
            main = {},
            sideboard = {},
            commander = {},
            companion = {},
            maybeboard = {},
        },
        warnings = {},
        errors = {},
        ignoredLines = {},
        skippedMaybeboardCards = 0,
        deckLabel = nil,
        lineCount = 0,
    }

    local currentSection = "main"
    local hasMainCards = false

    for rawLine in (normalized .. "\n"):gmatch("(.-)\n") do
        result.lineCount = result.lineCount + 1

        if result.lineCount > CONFIG.importer.maxInputLines then
            table.insert(
                result.errors,
                "The deck list exceeds the maximum of " .. tostring(CONFIG.importer.maxInputLines) .. " lines."
            )
            break
        end

        local line = DeckParser.stripLineDecorations(rawLine)

        if line == "" then
            if CONFIG.importer.blankLineStartsSideboard and hasMainCards and currentSection == "main" then
                currentSection = "sideboard"
            end
        else
            local commentBody = line:match("^//%s*(.*)$") or
                                line:match("^#%s*(.*)$") or
                                line:match("^;%s*(.*)$") or
                                line:match("^%-%-%s*(.*)$")

            if commentBody ~= nil then
                local commentSection = DeckParser.sectionFromText(commentBody)
                if commentSection then currentSection = commentSection end
            else
                local explicitSection = DeckParser.sectionFromText(line)
                if explicitSection then
                    currentSection = explicitSection
                else
                    local label = line:match("^[Dd]eck%s+[Nn]ame%s*:%s*(.+)$") or
                                  line:match("^[Nn]ame%s*:%s*(.+)$")

                    if label and trim(label) ~= "" then
                        result.deckLabel = trim(label)
                    elseif DeckParser.looksLikeMetadata(line) then
                        table.insert(result.ignoredLines, {
                            line = result.lineCount,
                            text = line,
                            reason = "metadata",
                        })
                    else
                        local entry, reason = DeckParser.parseCardLine(line, true)

                        if entry then
                            local targetSection = entry.forcedSection or currentSection
                            entry.forcedSection = nil
                            entry.sourceLine = result.lineCount

                            if not entry.name or trim(entry.name) == "" then
                                table.insert(result.warnings, "Line " .. result.lineCount .. " had an empty card name.")
                            elseif not entry.count or entry.count < 1 or entry.count ~= math.floor(entry.count) then
                                table.insert(result.warnings, "Line " .. result.lineCount .. " had an invalid card count.")
                            elseif entry.count > CONFIG.importer.maxCopiesPerEntry then
                                table.insert(
                                    result.errors,
                                    "Line " .. result.lineCount .. " requests " .. tostring(entry.count) ..
                                    " copies of " .. entry.name .. ", exceeding the per-entry limit of " ..
                                    tostring(CONFIG.importer.maxCopiesPerEntry) .. "."
                                )
                            elseif result.sections[targetSection] then
                                table.insert(result.sections[targetSection], entry)

                                if targetSection == "main" then hasMainCards = true end
                                if targetSection == "maybeboard" then
                                    result.skippedMaybeboardCards = result.skippedMaybeboardCards + entry.count
                                end
                            else
                                table.insert(result.sections.main, entry)
                                hasMainCards = true
                            end
                        elseif reason ~= "metadata" then
                            table.insert(result.warnings, "Could not parse line " .. result.lineCount .. ": " .. line)
                        end
                    end
                end
            end
        end
    end

    return result
end

-- ============================================================
--  Scryfall Identifier and Batch Resolver
-- ============================================================

local ScryfallFetcher = {}

function ScryfallFetcher.buildIdentifier(entry)
    if entry.set and entry.collector_number then
        return {
            set = string.lower(entry.set),
            collector_number = tostring(entry.collector_number),
        }
    elseif entry.set then
        return {
            name = entry.name,
            set = string.lower(entry.set),
        }
    end

    return { name = entry.name }
end

function ScryfallFetcher.entryKey(entry)
    if entry.set and entry.collector_number then
        return string.lower(entry.set) .. ":" .. tostring(entry.collector_number)
    elseif entry.set then
        return DeckParser.normalizeName(entry.name) .. "@" .. string.lower(entry.set)
    end

    return DeckParser.normalizeName(entry.name)
end

function ScryfallFetcher.cardSetCollectorKey(card)
    return string.lower(card.set or "") .. ":" .. tostring(card.collector_number or "")
end

function ScryfallFetcher.cardNameSetKey(card)
    return DeckParser.normalizeName(card.name or "") .. "@" .. string.lower(card.set or "")
end

function ScryfallFetcher.cardNameKey(card)
    return DeckParser.normalizeName(card.name or "")
end

function ScryfallFetcher.deduplicateEntries(entries)
    local uniqueMap = {}
    local countMap = {}
    local order = {}

    for _, entry in ipairs(entries or {}) do
        local key = ScryfallFetcher.entryKey(entry)
        if uniqueMap[key] then
            countMap[key] = countMap[key] + entry.count
        else
            uniqueMap[key] = entry
            countMap[key] = entry.count
            table.insert(order, key)
        end
    end

    local uniqueEntries = {}
    for _, key in ipairs(order) do
        table.insert(uniqueEntries, uniqueMap[key])
    end

    return uniqueEntries, countMap
end

function ScryfallFetcher.matchCard(entry, bySetCollector, byNameSet, byName)
    if entry.set and entry.collector_number then
        return bySetCollector[ScryfallFetcher.entryKey(entry)]
    elseif entry.set then
        return byNameSet[ScryfallFetcher.entryKey(entry)]
    end

    return byName[ScryfallFetcher.entryKey(entry)]
end

function ScryfallFetcher.fetchAll(entries, tag, isRelevant, onBatchProgress, callback)
    if #entries == 0 then
        callback({}, {}, nil)
        return
    end

    local batches = {}
    local batchSize = math.min(CONFIG.scryfall.batchSize, 75)

    for startIndex = 1, #entries, batchSize do
        local batchEntries = {}
        local identifiers = {}

        for index = startIndex, math.min(startIndex + batchSize - 1, #entries) do
            table.insert(batchEntries, entries[index])
            table.insert(identifiers, ScryfallFetcher.buildIdentifier(entries[index]))
        end

        table.insert(batches, {
            entries = batchEntries,
            identifiers = identifiers,
        })
    end

    local cardMap = {}
    local missingEntries = {}

    local function processBatch(batchIndex)
        if isRelevant and not isRelevant() then return end

        if batchIndex > #batches then
            callback(cardMap, missingEntries, nil)
            return
        end

        local batch = batches[batchIndex]

        ScryfallAPI.requestCollection(
            batch.identifiers,
            tag,
            isRelevant,
            function(foundCards, _, failure)
                if isRelevant and not isRelevant() then return end

                if failure then
                    callback(nil, nil, failure)
                    return
                end

                local bySetCollector = {}
                local byNameSet = {}
                local byName = {}

                for _, card in ipairs(foundCards or {}) do
                    bySetCollector[ScryfallFetcher.cardSetCollectorKey(card)] = card
                    byNameSet[ScryfallFetcher.cardNameSetKey(card)] = card
                    byName[ScryfallFetcher.cardNameKey(card)] = card
                end

                for _, entry in ipairs(batch.entries) do
                    local key = ScryfallFetcher.entryKey(entry)
                    local matched = ScryfallFetcher.matchCard(entry, bySetCollector, byNameSet, byName)

                    if matched then
                        cardMap[key] = matched
                    else
                        table.insert(missingEntries, entry)
                    end
                end

                if onBatchProgress then
                    onBatchProgress(batchIndex, #batches)
                end

                processBatch(batchIndex + 1)
            end
        )
    end

    processBatch(1)
end

-- ============================================================
--  Card Data Builder
--  Maintains legacy DFC memo compatibility.
-- ============================================================

local CardBuilder = {}

function CardBuilder.chooseImageURI(imageURIs)
    if type(imageURIs) ~= "table" then return nil end

    return imageURIs[CONFIG.card.imageQuality]
        or imageURIs.large
        or imageURIs.normal
        or imageURIs.small
        or imageURIs.png
end

function CardBuilder.addCacheBuster(url, card)
    if not url then return nil end
    if not CONFIG.card.cacheBustLowResolution then return url end
    if card and card.image_status == "highres_scan" then return url end

    local separator = url:find("?", 1, true) and "&" or "?"
    return url .. separator .. "tts_cache=" .. os.date("%Y%m%d")
end

function CardBuilder.formattedName(face, typeSuffix, fallbackCMC)
    face = face or {}

    local cmc = face.cmc
    if cmc == nil then cmc = fallbackCMC end
    if cmc == nil then cmc = 0 end

    local name = cleanText(face.name or ""):gsub('"', "")
    local typeLine = cleanText(face.type_line or "")
    local suffix = typeSuffix and (" " .. tostring(typeSuffix)) or ""

    return string.format("%s\n%s CMC %s%s", name, typeLine, tostring(cmc), suffix):gsub("%s+$", "")
end

function CardBuilder.getCardOracleText(face)
    face = face or {}
    local output = cleanText(face.oracle_text or "")

    if face.power ~= nil or face.toughness ~= nil then
        output = output .. "\n[b]" .. tostring(face.power or "?") .. "/" ..
            tostring(face.toughness or "?") .. "[/b]"
    elseif face.loyalty ~= nil then
        output = output .. "\n[b]" .. tostring(face.loyalty) .. "[/b]"
    elseif face.defense ~= nil then
        output = output .. "\n[b]Defense " .. tostring(face.defense) .. "[/b]"
    end

    return output
end

function CardBuilder.memoSafe(value)
    -- The downstream Deck Box parser uses pipe-delimited fields.
    return cleanText(value or ""):gsub("|", "¦")
end

function CardBuilder.createCardData(card, deckID)
    if type(card) ~= "table" or not card.name then
        return nil, "Scryfall returned incomplete card data."
    end

    local cardName = nil
    local cardOracle = nil
    local faceURL = nil
    local backFaceURL = nil
    local backFaceName = nil
    local backFaceDescription = nil

    if type(card.card_faces) == "table" and #card.card_faces > 0 then
        if card.image_uris then
            -- Split, adventure, flip, aftermath, and similar single-image layouts.
            cardName = CardBuilder.formattedName(card.card_faces[1], nil, card.cmc)

            local descriptions = {}
            for _, face in ipairs(card.card_faces) do
                table.insert(
                    descriptions,
                    CardBuilder.formattedName(face, nil, card.cmc) .. "\n" .. CardBuilder.getCardOracleText(face)
                )
            end
            cardOracle = table.concat(descriptions, "\n")

            faceURL = CardBuilder.chooseImageURI(card.image_uris)
        elseif #card.card_faces >= 2 then
            -- Transform, modal DFC, meld result, reversible, and true two-image layouts.
            local front = card.card_faces[1]
            local back = card.card_faces[2]

            cardName = CardBuilder.formattedName(front, "DFC", card.cmc)
            cardOracle = CardBuilder.getCardOracleText(front)
            faceURL = CardBuilder.chooseImageURI(front.image_uris)
            backFaceURL = CardBuilder.chooseImageURI(back.image_uris)
            backFaceName = CardBuilder.formattedName(back, "DFC", card.cmc)
            backFaceDescription = CardBuilder.getCardOracleText(back)
        else
            return nil, "Card had faces but no usable image data: " .. tostring(card.name)
        end
    else
        cardName = CardBuilder.formattedName(card, nil, card.cmc)
        cardOracle = CardBuilder.getCardOracleText(card)
        faceURL = CardBuilder.chooseImageURI(card.image_uris)
    end

    faceURL = CardBuilder.addCacheBuster(faceURL, card)
    backFaceURL = CardBuilder.addCacheBuster(backFaceURL, card)

    if not faceURL or faceURL == "" then
        return nil, "No usable front image was available for " .. tostring(card.name)
    end

    if backFaceName and (not backFaceURL or backFaceURL == "") then
        return nil, "No usable back image was available for " .. tostring(card.name)
    end

    local identity = tostring(card.oracle_id or card.id or "")
    local memo = identity

    if backFaceURL then
        memo = identity
            .. "|BFACE=" .. CardBuilder.memoSafe(backFaceURL)
            .. "|BNAME=" .. CardBuilder.memoSafe(backFaceName)
            .. "|BDESC=" .. CardBuilder.memoSafe(backFaceDescription)
    end

    local customDeckDefinition = {
        FaceURL = faceURL,
        BackURL = CONFIG.card.backURL,
        NumWidth = 1,
        NumHeight = 1,
        Type = 0,
        BackIsHidden = true,
        UniqueBack = false,
    }

    return {
        Transform = {
            posX = 0, posY = 0, posZ = 0,
            rotX = 0, rotY = 0, rotZ = 0,
            scaleX = 1, scaleY = 1, scaleZ = 1,
        },
        Name = "Card",
        Nickname = cardName,
        Description = cardOracle,
        Memo = memo,
        CardID = deckID * 100,
        CustomDeck = {
            [deckID] = customDeckDefinition,
        },
    }, nil
end

-- ============================================================
--  TTS Deck Builder and Spawner
-- ============================================================

local DeckSpawner = {}

function DeckSpawner.buildDeck(entries, countMap, cardMap, deckName)
    local deck = {
        Transform = {
            posX = 0, posY = 0, posZ = 0,
            rotX = 0, rotY = 180, rotZ = 0,
            scaleX = 1, scaleY = 1, scaleZ = 1,
        },
        Name = "Deck",
        Nickname = deckName,
        DeckIDs = {},
        CustomDeck = {},
        ContainedObjects = {},
    }

    local report = {
        requested = 0,
        built = 0,
        missing = 0,
        missingNames = {},
        buildErrors = {},
    }

    local nextDeckID = 0

    for _, entry in ipairs(entries or {}) do
        local key = ScryfallFetcher.entryKey(entry)
        local copies = tonumber(countMap[key]) or tonumber(entry.count) or 1
        local card = cardMap[key]

        report.requested = report.requested + copies

        if not card then
            report.missing = report.missing + copies
            table.insert(report.missingNames, entry.name)
        else
            nextDeckID = nextDeckID + 1
            local baseCardData, buildError = CardBuilder.createCardData(card, nextDeckID)

            if not baseCardData then
                report.missing = report.missing + copies
                table.insert(report.missingNames, entry.name)
                table.insert(report.buildErrors, buildError or ("Could not build " .. entry.name))
            else
                deck.CustomDeck[nextDeckID] = deepCopy(baseCardData.CustomDeck[nextDeckID])

                for _ = 1, copies do
                    local cardData = deepCopy(baseCardData)
                    table.insert(deck.ContainedObjects, cardData)
                    table.insert(deck.DeckIDs, cardData.CardID)
                    report.built = report.built + 1
                end
            end
        end
    end

    if report.built == 0 then
        return nil, report
    end

    if report.built == 1 then
        return deck.ContainedObjects[1], report
    end

    return deck, report
end

function DeckSpawner.getSpawnAnchor(playerColor)
    local player = Player[playerColor]
    if not player then
        return nil, nil, "Could not find player " .. tostring(playerColor) .. "."
    end

    if player.seated and player.getHandCount and player.getHandCount() > 0 then
        local hand = player.getHandTransform(1)
        if hand and hand.position then
            local basePosition = vectorAdd(
                hand.position,
                vectorScale(hand.forward or makeVector(0, 0, 1), CONFIG.spawn.distanceForwardFromHand)
            )
            basePosition = vectorAdd(basePosition, makeVector(0, CONFIG.spawn.heightAboveAnchor, 0))
            return basePosition, hand.right or makeVector(1, 0, 0), nil
        end
    end

    if CONFIG.importer.allowPointerSpawnFallback and player.getPointerPosition then
        local pointer = player.getPointerPosition()
        if pointer then
            local basePosition = vectorAdd(pointer, makeVector(0, CONFIG.spawn.heightAboveAnchor, 0))
            return basePosition, makeVector(1, 0, 0), nil
        end
    end

    return nil, nil, "Take a seat or point at an open area before importing."
end

function DeckSpawner.destroyObjects(objects)
    for _, object in ipairs(objects or {}) do
        if object then pcall(function() destroyObject(object) end) end
    end
end

function DeckSpawner.spawnImportedDeck(job, sections, cardMaps, countMaps, playerColor, deckLabel, isRelevant, onProgress, callback)
    local basePosition, rightDirection, anchorError = DeckSpawner.getSpawnAnchor(playerColor)
    if not basePosition then
        callback(nil, anchorError)
        return
    end

    local spawnSpecs = {}
    local aggregate = {
        requested = 0,
        built = 0,
        missing = 0,
        missingNames = {},
        buildErrors = {},
        objectCount = 0,
        sectionReports = {},
        spawnedObjects = {},
    }

    local sectionOffsets = {
        main = 0,
        sideboard = 1,
        commander = 2,
        companion = 3,
    }

    for _, sectionName in ipairs(FETCH_SECTION_ORDER) do
        local entries = sections[sectionName] or {}
        if #entries > 0 then
            local suffix = ""
            if sectionName ~= "main" then suffix = " - " .. SECTION_LABELS[sectionName] end

            local objectData, report = DeckSpawner.buildDeck(
                entries,
                countMaps[sectionName] or {},
                cardMaps[sectionName] or {},
                deckLabel .. suffix
            )

            aggregate.sectionReports[sectionName] = report
            aggregate.requested = aggregate.requested + report.requested
            aggregate.built = aggregate.built + report.built
            aggregate.missing = aggregate.missing + report.missing

            for _, name in ipairs(report.missingNames) do table.insert(aggregate.missingNames, name) end
            for _, err in ipairs(report.buildErrors) do table.insert(aggregate.buildErrors, err) end

            if objectData then
                local offset = sectionOffsets[sectionName] * CONFIG.spawn.sectionSpacing
                local position = vectorAdd(basePosition, vectorScale(rightDirection, offset))

                table.insert(spawnSpecs, {
                    sectionName = sectionName,
                    data = objectData,
                    position = position,
                })
            end
        end
    end

    if #spawnSpecs == 0 then
        callback(aggregate, "No cards could be built into TTS objects.")
        return
    end

    local aborted = false

    local function abort(message)
        if aborted then return end
        aborted = true

        if CONFIG.importer.cleanupPartialSpawnsOnFailure then
            DeckSpawner.destroyObjects(aggregate.spawnedObjects)
            aggregate.spawnedObjects = {}
        end

        callback(aggregate, message)
    end

    local function spawnNext(index)
        if aborted then return end

        if isRelevant and not isRelevant() then
            aborted = true
            if CONFIG.importer.cleanupPartialSpawnsOnFailure then
                DeckSpawner.destroyObjects(aggregate.spawnedObjects)
            end
            return
        end

        if index > #spawnSpecs then
            aggregate.objectCount = #aggregate.spawnedObjects
            callback(aggregate, nil)
            return
        end

        local spec = spawnSpecs[index]
        if onProgress then
            onProgress(index, #spawnSpecs, spec.sectionName)
        end

        local ok, err = pcall(function()
            spawnObjectData({
                data = spec.data,
                position = spec.position,
                callback_function = function(spawnedObject)
                    if aborted then
                        if spawnedObject and CONFIG.importer.cleanupPartialSpawnsOnFailure then
                            pcall(function() destroyObject(spawnedObject) end)
                        end
                        return
                    end

                    if isRelevant and not isRelevant() then
                        if spawnedObject and CONFIG.importer.cleanupPartialSpawnsOnFailure then
                            pcall(function() destroyObject(spawnedObject) end)
                        end
                        return
                    end

                    table.insert(aggregate.spawnedObjects, spawnedObject)

                    Wait.time(function()
                        spawnNext(index + 1)
                    end, CONFIG.spawn.delayBetweenObjects)
                end,
            })
        end)

        if not ok then
            abort("TTS could not spawn " .. SECTION_LABELS[spec.sectionName] .. ": " .. tostring(err))
        end
    end

    spawnNext(1)
end

-- ============================================================
--  Global XML UI Manager
--  Owns one GUID-scoped root and safely replaces only its UI.
-- ============================================================

UIManager = {
    host = nil,
    guid = nil,
    rootID = nil,
    assetName = nil,
    ready = false,
    installing = false,
    installGeneration = 0,
    drafts = {},
    panelOpen = {},
    statusText = {},
    statusColor = {},
    busy = {},
}

function UIManager:id(color, suffix)
    return "mtgdi_" .. self.guid .. "_" .. string.lower(color) .. "_" .. suffix
end

function UIManager:callbackName(color, suffix)
    return "mtgdi_" .. string.lower(color) .. "_" .. suffix
end

function UIManager:stripPanelByID(xml, panelID)
    if type(xml) ~= "string" or xml == "" then return xml or "" end

    local target = 'id="' .. panelID .. '"'
    local idPosition = xml:find(target, 1, true)
    if not idPosition then return xml end

    local panelStart = nil
    local searchPosition = 1

    while true do
        local found = xml:find("<Panel", searchPosition, true)
        if not found or found > idPosition then break end
        panelStart = found
        searchPosition = found + 6
    end

    if not panelStart then return xml end

    local depth = 0
    local cursor = panelStart

    while cursor <= #xml do
        local nextOpen = xml:find("<Panel", cursor, true)
        local nextClose = xml:find("</Panel>", cursor, true)

        if nextOpen and (not nextClose or nextOpen < nextClose) then
            depth = depth + 1
            cursor = nextOpen + 6
        elseif nextClose then
            depth = depth - 1
            local closeEnd = nextClose + #"</Panel>" - 1

            if depth == 0 then
                return xml:sub(1, panelStart - 1) .. xml:sub(closeEnd + 1)
            end

            cursor = closeEnd + 1
        else
            break
        end
    end

    return xml
end

function UIManager:removeOwnedUI(xml)
    local cleaned = self:stripPanelByID(xml or "", self.rootID)

    -- Remove panels generated by the original v1 script after an object-script reload.
    for _, color in ipairs(PLAYER_COLORS) do
        cleaned = self:stripPanelByID(cleaned, "deck-import-" .. color)
    end

    return cleaned
end

function UIManager:mergeAssets(existingAssets)
    local assets = {}
    local replaced = false

    for _, asset in ipairs(existingAssets or {}) do
        if asset.name == self.assetName then
            table.insert(assets, {
                name = self.assetName,
                url = CONFIG.ui.backgroundURL,
            })
            replaced = true
        else
            table.insert(assets, asset)
        end
    end

    if not replaced then
        table.insert(assets, {
            name = self.assetName,
            url = CONFIG.ui.backgroundURL,
        })
    end

    return assets
end

function UIManager:buildPlayerPanel(color)
    local guid = self.guid
    local panelID = self:id(color, "panel")
    local inputID = self:id(color, "input")
    local statusID = self:id(color, "status")
    local importID = self:id(color, "import")
    local clearID = self:id(color, "clear")
    local cancelID = self:id(color, "cancel")

    local closeCallback = self:callbackName(color, "close")
    local inputCallback = self:callbackName(color, "input")
    local importCallback = self:callbackName(color, "import")
    local clearCallback = self:callbackName(color, "clear")
    local cancelCallback = self:callbackName(color, "cancel")

    return [[
  <Panel id="]] .. panelID .. [["
         width="]] .. tostring(CONFIG.ui.panelWidth) .. [[" height="]] .. tostring(CONFIG.ui.panelHeight) .. [["
         visibility="]] .. color .. [["
         rectAlignment="MiddleCenter"
         allowDragging="true"
         returnToOriginalPositionWhenReleased="false"
         active="false">

    <Image image="]] .. self.assetName .. [[" color="rgba(0.07,0.07,0.085,0.98)"
           preserveAspect="false" rectAlignment="MiddleCenter"
           width="]] .. tostring(CONFIG.ui.panelWidth) .. [[" height="]] .. tostring(CONFIG.ui.panelHeight) .. [["
           raycastTarget="false" />

    <Image image="]] .. self.assetName .. [[" color="rgba(0.31,0.63,0.31,0.95)"
           preserveAspect="false" rectAlignment="UpperLeft"
           offsetXY="0 0" width="]] .. tostring(CONFIG.ui.panelWidth) .. [[" height="4"
           raycastTarget="false" />

    <Text text="MTG Deck Importer" fontSize="24" fontStyle="Bold" color="#E6E6E6"
          alignment="MiddleLeft" rectAlignment="UpperLeft"
          offsetXY="20 -14" width="400" height="36" />

    <Text text="v]] .. SCRIPT_VERSION .. [[" fontSize="14" color="#777777"
          alignment="MiddleLeft" rectAlignment="UpperLeft"
          offsetXY="244 -20" width="100" height="24" />

    <Button onClick="]] .. guid .. [[/]] .. closeCallback .. [["
            text="X" fontSize="18" fontStyle="Bold"
            rectAlignment="UpperLeft" offsetXY="610 -10" width="30" height="30"
            colors="rgba(0.63,0.16,0.16,0.9)|rgba(0.86,0.24,0.24,1)|rgba(0.47,0.12,0.12,0.9)|rgba(0.31,0.08,0.08,0.5)"
            textColor="#DDDDDD" />

    <Text text="Paste your deck list below:" fontSize="16" color="#AAAAAA"
          alignment="MiddleLeft" rectAlignment="UpperLeft"
          offsetXY="20 -54" width="300" height="22" />

    <Text text="[?]" fontSize="16" color="#6699EE"
          alignment="MiddleLeft" rectAlignment="UpperLeft"
          offsetXY="320 -54" width="30" height="22"
          tooltipPosition="Left" tooltipBackgroundColor="rgb(0,0,0)"
          tooltip="Supported formats:&#10;1. Simple: 4 Lightning Bolt&#10;2. With x: 4x Lightning Bolt&#10;3. .dec: 1 [M10] Lightning Bolt&#10;4. Arena: 1 Lightning Bolt (M10) 146&#10;5. Name only: Lightning Bolt&#10;&#10;Sections:&#10;  Main / Deck / Mainboard&#10;  Sideboard / Commander / Companion&#10;  Maybeboard is parsed but intentionally skipped&#10;  // Sideboard and SB: prefixes are supported&#10;&#10;A blank line after main-deck cards starts the sideboard.&#10;DFC entries may use the front-face name." />

    <Image image="]] .. self.assetName .. [[" color="rgba(0.11,0.11,0.125,0.99)"
           preserveAspect="false" rectAlignment="UpperLeft"
           offsetXY="20 -82" width="610" height="395" raycastTarget="false" />

    <InputField id="]] .. inputID .. [["
                onEndEdit="]] .. guid .. [[/]] .. inputCallback .. [["
                onValueChanged="]] .. guid .. [[/]] .. inputCallback .. [["
                lineType="MultiLineNewLine"
                characterLimit="]] .. tostring(CONFIG.importer.maxInputCharacters) .. [["
                placeholder="4 Lightning Bolt&#10;4 Counterspell&#10;2 Treasure Map&#10;...&#10;&#10;Sideboard&#10;2 Negate"
                fontSize="16" rectAlignment="UpperLeft"
                offsetXY="20 -82" width="610" height="395"
                colors="rgba(0.11,0.11,0.125,0.99)|rgba(0.13,0.13,0.15,1)|rgba(0.11,0.11,0.125,0.99)|rgba(0.09,0.09,0.1,0.6)"
                textColor="#D0D0D0"
                caretWidth="2" caretColor="#88CC88"
                selectionColor="rgba(0.31,0.55,0.31,0.4)" />

    <Text id="]] .. statusID .. [[" text="Ready." fontSize="14" color="#CCCCCC"
          alignment="MiddleLeft" rectAlignment="UpperLeft"
          offsetXY="20 -487" width="600" height="52" />

    <Button id="]] .. clearID .. [[" onClick="]] .. guid .. [[/]] .. clearCallback .. [["
            text="Clear" fontSize="16"
            rectAlignment="UpperLeft" offsetXY="370 -548" width="80" height="36"
            colors="rgba(0.22,0.22,0.24,0.95)|rgba(0.29,0.29,0.32,1)|rgba(0.18,0.18,0.20,0.95)|rgba(0.14,0.14,0.16,0.5)"
            textColor="#AAAAAA" />

    <Button id="]] .. cancelID .. [[" onClick="]] .. guid .. [[/]] .. cancelCallback .. [["
            text="Cancel" fontSize="16" interactable="false"
            rectAlignment="UpperLeft" offsetXY="458 -548" width="82" height="36"
            colors="rgba(0.48,0.22,0.08,0.95)|rgba(0.67,0.31,0.11,1)|rgba(0.37,0.16,0.05,0.95)|rgba(0.22,0.10,0.03,0.5)"
            textColor="#FFE0C0" />

    <Button id="]] .. importID .. [[" onClick="]] .. guid .. [[/]] .. importCallback .. [["
            text="IMPORT" fontSize="19" fontStyle="Bold"
            rectAlignment="UpperLeft" offsetXY="548 -546" width="82" height="40"
            colors="rgba(0.12,0.43,0.12,0.95)|rgba(0.16,0.59,0.16,1)|rgba(0.10,0.35,0.10,0.95)|rgba(0.08,0.24,0.08,0.5)"
            textColor="#DDFFDD" />

    <Text text="Scryfall API  |  Exact-print matching  |  MTG Deck Box DFC compatible"
          fontSize="12" color="#555555" alignment="MiddleCenter"
          rectAlignment="UpperLeft" offsetXY="20 -591" width="610" height="20" />
  </Panel>
]]
end

function UIManager:buildXML()
    local panels = {}
    for _, color in ipairs(PLAYER_COLORS) do
        table.insert(panels, self:buildPlayerPanel(color))
    end

    return '<Panel id="' .. self.rootID .. '" active="true">\n' ..
        table.concat(panels, "\n") ..
        "\n</Panel>"
end

function UIManager:waitUntilNotLoading(callback, attemptsRemaining)
    attemptsRemaining = attemptsRemaining or 200

    if not UI.loading then
        callback(true)
        return
    end

    if attemptsRemaining <= 0 then
        callback(false)
        return
    end

    Wait.time(function()
        self:waitUntilNotLoading(callback, attemptsRemaining - 1)
    end, 0.05)
end

function UIManager:applyPlayerState(color)
    if not self.ready then return end

    UI.setAttribute(self:id(color, "panel"), "active", self.panelOpen[color] and "true" or "false")
    UI.setAttribute(self:id(color, "input"), "text", self.drafts[color] or "")
    UI.setAttribute(self:id(color, "status"), "text", self.statusText[color] or "Ready.")
    UI.setAttribute(self:id(color, "status"), "color", self.statusColor[color] or "#CCCCCC")
    self:setBusy(color, self.busy[color] == true)
end

function UIManager:applyAllState()
    for _, color in ipairs(PLAYER_COLORS) do
        self:applyPlayerState(color)
    end
end

function UIManager:install(retryCount)
    retryCount = retryCount or 0
    if self.installing then return end

    self.installing = true
    self.ready = false
    self.installGeneration = self.installGeneration + 1
    local generation = self.installGeneration

    self:waitUntilNotLoading(function(readyToWrite)
        if generation ~= self.installGeneration then return end

        if not readyToWrite then
            self.installing = false
            logMessage("error", "Global UI stayed busy; importer UI could not be installed.")
            return
        end

        local existingXML = UI.getXml() or ""
        local cleanedXML = self:removeOwnedUI(existingXML)
        local combinedXML = cleanedXML .. "\n" .. self:buildXML()
        local assets = self:mergeAssets(UI.getCustomAssets() or {})

        local ok, err = pcall(function()
            UI.setXml(combinedXML, assets)
        end)

        if not ok then
            self.installing = false
            logMessage("error", "Could not set importer UI XML: " .. tostring(err))
            return
        end

        self:waitUntilNotLoading(function(writeFinished)
            if generation ~= self.installGeneration then return end
            self.installing = false

            if not writeFinished then
                logMessage("error", "Importer UI did not finish loading.")
                return
            end

            local currentXML = UI.getXml() or ""
            if not currentXML:find('id="' .. self.rootID .. '"', 1, true) then
                if retryCount < 3 then
                    Wait.time(function() self:install(retryCount + 1) end, 0.15)
                else
                    logMessage("error", "Importer UI was overwritten by another UI update.")
                end
                return
            end

            self.ready = true
            self:applyAllState()
        end)
    end)
end

function UIManager:setStatus(color, text, hexColor)
    self.statusText[color] = tostring(text or "")
    self.statusColor[color] = hexColor or "#CCCCCC"

    if self.ready then
        UI.setAttribute(self:id(color, "status"), "text", self.statusText[color])
        UI.setAttribute(self:id(color, "status"), "color", self.statusColor[color])
    end
end

function UIManager:setBusy(color, busy)
    self.busy[color] = busy == true
    if not self.ready then return end

    local normalInteractable = busy and "false" or "true"
    UI.setAttribute(self:id(color, "input"), "interactable", normalInteractable)
    UI.setAttribute(self:id(color, "clear"), "interactable", normalInteractable)
    UI.setAttribute(self:id(color, "import"), "interactable", normalInteractable)
    UI.setAttribute(self:id(color, "cancel"), "interactable", busy and "true" or "false")
end

function UIManager:show(color)
    if not containsValue(PLAYER_COLORS, color) then
        broadcast(color, "Unsupported player color for importer UI.", "error")
        return
    end

    self.panelOpen[color] = true

    if self.ready then
        UI.setAttribute(self:id(color, "panel"), "active", "true")
    else
        self:install()
        broadcast(color, "Importer UI is loading; click the importer again if it does not open automatically.", "info")
    end
end

function UIManager:hide(color)
    self.panelOpen[color] = false
    if self.ready then
        UI.setAttribute(self:id(color, "panel"), "active", "false")
    end
end

function UIManager:clearDraft(color)
    if self.busy[color] then return end
    self.drafts[color] = ""

    if self.ready then
        UI.setAttribute(self:id(color, "input"), "text", "")
    end

    self:setStatus(color, "Ready.", "#CCCCCC")
end

function UIManager:registerCallbacks()
    for _, color in ipairs(PLAYER_COLORS) do
        local fixedColor = color

        _G[self:callbackName(color, "close")] = function()
            UIManager:hide(fixedColor)
        end

        _G[self:callbackName(color, "input")] = function(_, value, _)
            if not UIManager.busy[fixedColor] then
                UIManager.drafts[fixedColor] = tostring(value or "")
            end
        end

        _G[self:callbackName(color, "import")] = function()
            if ImportManager then
                ImportManager:start(UIManager.drafts[fixedColor] or "", fixedColor)
            end
        end

        _G[self:callbackName(color, "clear")] = function()
            UIManager:clearDraft(fixedColor)
        end

        _G[self:callbackName(color, "cancel")] = function()
            if ImportManager then ImportManager:cancel(fixedColor) end
        end
    end
end

function UIManager:initialize(host, restoredDrafts)
    self.host = host
    self.guid = host.getGUID()
    self.rootID = "mtgdi_" .. self.guid .. "_root"
    self.assetName = "mtgdi_bg_" .. self.guid
    self.drafts = restoredDrafts or {}

    for _, color in ipairs(PLAYER_COLORS) do
        self.drafts[color] = tostring(self.drafts[color] or "")
        self.panelOpen[color] = false
        self.statusText[color] = "Ready."
        self.statusColor[color] = "#CCCCCC"
        self.busy[color] = false
    end

    self:registerCallbacks()
    self:install()
end

function UIManager:remove()
    if not self.rootID or UI.loading then return end

    local existingXML = UI.getXml() or ""
    local cleanedXML = self:removeOwnedUI(existingXML)

    if cleanedXML ~= existingXML then
        pcall(function()
            UI.setXml(cleanedXML, UI.getCustomAssets() or {})
        end)
    end
end

-- ============================================================
--  Import Orchestrator
-- ============================================================

ImportManager = {
    jobs = {},
    nextJobID = 0,
}

function ImportManager:get(color)
    return self.jobs[color]
end

function ImportManager:isCurrent(job)
    return job and self.jobs[job.playerColor] == job and not job.finished and not job.cancelled
end

function ImportManager:anyActive()
    return next(self.jobs) ~= nil
end

function ImportManager:update(job, message, hexColor, shouldBroadcast)
    if not self:isCurrent(job) then return end
    UIManager:setStatus(job.playerColor, message, hexColor or "#FFCC00")
    if shouldBroadcast then broadcast(job.playerColor, message, "info") end
end

function ImportManager:cleanupSpawned(job)
    if CONFIG.importer.cleanupPartialSpawnsOnFailure and job and job.spawnedObjects then
        DeckSpawner.destroyObjects(job.spawnedObjects)
        job.spawnedObjects = {}
    end
end

function ImportManager:finishFailure(job, message, kind)
    if not job or self.jobs[job.playerColor] ~= job then return end

    job.finished = true
    self.jobs[job.playerColor] = nil
    RequestScheduler:cancelTag(job.tag)
    self:cleanupSpawned(job)

    UIManager:setBusy(job.playerColor, false)
    UIManager:setStatus(job.playerColor, tostring(message), "#FF6666")
    broadcast(job.playerColor, tostring(message), kind or "error")
end

function ImportManager:finishSuccess(job, result)
    if not self:isCurrent(job) then return end

    job.finished = true
    self.jobs[job.playerColor] = nil
    RequestScheduler:cancelTag(job.tag)

    local message = "Import complete: " .. tostring(result.built) .. "/" ..
        tostring(result.requested) .. " cards spawned in " .. tostring(result.objectCount) .. " object(s)."

    if result.missing > 0 then
        message = message .. " Missing " .. tostring(result.missing) .. " card(s)."
    end

    if job.parseResult.skippedMaybeboardCards > 0 then
        message = message .. " Skipped " .. tostring(job.parseResult.skippedMaybeboardCards) .. " maybeboard card(s)."
    end

    if #job.parseResult.warnings > 0 then
        message = message .. " Parser warnings: " .. tostring(#job.parseResult.warnings) .. "."
    end

    local missingDetail = ""
    if #result.missingNames > 0 then
        missingDetail = " Missing: " .. joinLimited(result.missingNames, 12, 300) .. "."
    end

    UIManager:setBusy(job.playerColor, false)
    UIManager:setStatus(
        job.playerColor,
        message .. missingDetail,
        result.missing > 0 and "#FFB45E" or "#66FF66"
    )
    broadcast(job.playerColor, message, result.missing > 0 and "warning" or "success")

    if missingDetail ~= "" then
        broadcast(job.playerColor, trim(missingDetail), "warning")
    end

    if #result.buildErrors > 0 then
        broadcast(
            job.playerColor,
            "Card build warnings: " .. joinLimited(result.buildErrors, 6, 350),
            "warning"
        )
    end
end

function ImportManager:safeJobInvoke(job, label, callback)
    if not self:isCurrent(job) then return false end

    local ok, err = pcall(callback)
    if not ok then
        self:finishFailure(job, "Importer internal error during " .. label .. ": " .. tostring(err), "error")
        return false
    end

    return true
end

function ImportManager:validateParsedDeck(job)
    local parseResult = job.parseResult

    if #parseResult.errors > 0 then
        return false, joinLimited(parseResult.errors, 5, 600)
    end

    local totalCards = 0
    local totalUnique = 0

    job.dedupedSections = {}
    job.countMaps = {}
    job.totalBatches = 0

    for _, sectionName in ipairs(FETCH_SECTION_ORDER) do
        local entries = parseResult.sections[sectionName] or {}
        local deduped, countMap = ScryfallFetcher.deduplicateEntries(entries)

        job.dedupedSections[sectionName] = deduped
        job.countMaps[sectionName] = countMap
        totalUnique = totalUnique + #deduped

        if #deduped > 0 then
            job.totalBatches = job.totalBatches + math.ceil(#deduped / math.min(CONFIG.scryfall.batchSize, 75))
        end

        for _, entry in ipairs(entries) do
            totalCards = totalCards + entry.count
        end
    end

    if totalCards == 0 then
        return false, "No importable cards were found. Maybeboard entries are intentionally skipped."
    end

    if totalCards > CONFIG.importer.maxTotalCards then
        return false, "The deck requests " .. tostring(totalCards) .. " cards, exceeding the limit of " ..
            tostring(CONFIG.importer.maxTotalCards) .. "."
    end

    if totalUnique > CONFIG.importer.maxUniqueCards then
        return false, "The deck contains " .. tostring(totalUnique) .. " unique card references, exceeding the limit of " ..
            tostring(CONFIG.importer.maxUniqueCards) .. "."
    end

    job.totalCards = totalCards
    job.totalUnique = totalUnique
    return true
end

function ImportManager:fetchSections(job, sectionIndex)
    if not self:isCurrent(job) then return end

    if sectionIndex > #FETCH_SECTION_ORDER then
        self:buildAndSpawn(job)
        return
    end

    local sectionName = FETCH_SECTION_ORDER[sectionIndex]
    local entries = job.dedupedSections[sectionName] or {}

    if #entries == 0 then
        job.cardMaps[sectionName] = {}
        job.missingEntries[sectionName] = {}
        self:fetchSections(job, sectionIndex + 1)
        return
    end

    self:update(
        job,
        "Fetching " .. SECTION_LABELS[sectionName] .. " from Scryfall...",
        "#FFCC00",
        false
    )

    ScryfallFetcher.fetchAll(
        entries,
        job.tag,
        function() return ImportManager:isCurrent(job) end,
        function(batchIndex, totalSectionBatches)
            if not ImportManager:isCurrent(job) then return end
            job.completedBatches = job.completedBatches + 1

            ImportManager:update(
                job,
                "Fetching " .. SECTION_LABELS[sectionName] .. ": batch " ..
                tostring(batchIndex) .. "/" .. tostring(totalSectionBatches) ..
                " (overall " .. tostring(job.completedBatches) .. "/" .. tostring(job.totalBatches) .. ")",
                "#FFCC00",
                false
            )
        end,
        function(cardMap, missingEntries, failure)
            ImportManager:safeJobInvoke(job, "Scryfall response", function()
                if failure then
                    ImportManager:finishFailure(
                        job,
                        "Scryfall request failed (HTTP " .. tostring(failure.code or 0) .. "): " ..
                        tostring(failure.message or "unknown error"),
                        "error"
                    )
                    return
                end

                job.cardMaps[sectionName] = cardMap or {}
                job.missingEntries[sectionName] = missingEntries or {}
                ImportManager:fetchSections(job, sectionIndex + 1)
            end)
        end
    )
end

function ImportManager:buildAndSpawn(job)
    if not self:isCurrent(job) then return end

    self:update(job, "Building Tabletop Simulator deck objects...", "#FFCC00", false)
    job.phase = "spawning"

    local label = job.parseResult.deckLabel or "Imported Deck"

    DeckSpawner.spawnImportedDeck(
        job,
        job.dedupedSections,
        job.cardMaps,
        job.countMaps,
        job.playerColor,
        label,
        function() return ImportManager:isCurrent(job) end,
        function(index, total, sectionName)
            ImportManager:update(
                job,
                "Spawning " .. SECTION_LABELS[sectionName] .. " (" .. tostring(index) .. "/" .. tostring(total) .. ")...",
                "#FFCC00",
                false
            )
        end,
        function(result, spawnError)
            ImportManager:safeJobInvoke(job, "TTS spawning", function()
                if result and result.spawnedObjects then
                    job.spawnedObjects = result.spawnedObjects
                end

                if spawnError then
                    ImportManager:finishFailure(job, spawnError, "error")
                    return
                end

                ImportManager:finishSuccess(job, result)
            end)
        end
    )
end

function ImportManager:run(job)
    if not self:isCurrent(job) then return end

    self:update(job, "Parsing and validating deck list...", "#FFCC00", false)
    job.parseResult = DeckParser.parse(job.deckText)

    local valid, validationError = self:validateParsedDeck(job)
    if not valid then
        self:finishFailure(job, validationError, "error")
        return
    end

    job.cardMaps = {}
    job.missingEntries = {}
    job.completedBatches = 0
    job.phase = "fetching"

    self:update(
        job,
        "Found " .. tostring(job.totalCards) .. " cards (" .. tostring(job.totalUnique) ..
        " unique). Fetching from Scryfall...",
        "#FFCC00",
        true
    )

    self:fetchSections(job, 1)
end

function ImportManager:start(deckText, playerColor)
    if self.jobs[playerColor] then
        broadcast(playerColor, "An import is already running for you. Cancel it before starting another.", "warning")
        return
    end

    deckText = tostring(deckText or "")

    if trim(deckText) == "" then
        UIManager:setStatus(playerColor, "Paste a deck list before importing.", "#FF6666")
        broadcast(playerColor, "Paste a deck list before importing.", "error")
        return
    end

    if #deckText > CONFIG.importer.maxInputCharacters then
        local message = "The deck list contains " .. tostring(#deckText) .. " characters; the limit is " ..
            tostring(CONFIG.importer.maxInputCharacters) .. "."
        UIManager:setStatus(playerColor, message, "#FF6666")
        broadcast(playerColor, message, "error")
        return
    end

    self.nextJobID = self.nextJobID + 1
    local job = {
        id = self.nextJobID,
        tag = "import:" .. tostring(self.nextJobID) .. ":" .. tostring(playerColor),
        playerColor = playerColor,
        deckText = deckText,
        cancelled = false,
        finished = false,
        phase = "starting",
        spawnedObjects = {},
    }

    self.jobs[playerColor] = job
    UIManager:setBusy(playerColor, true)
    UIManager:setStatus(playerColor, "Starting import...", "#FFCC00")

    Wait.time(function()
        if ImportManager:isCurrent(job) then
            ImportManager:finishFailure(
                job,
                "Import timed out after " .. tostring(CONFIG.importer.importTimeoutSeconds) .. " seconds.",
                "error"
            )
        end
    end, CONFIG.importer.importTimeoutSeconds)

    self:safeJobInvoke(job, "startup", function()
        self:run(job)
    end)
end

function ImportManager:cancel(playerColor)
    local job = self.jobs[playerColor]
    if not job then
        UIManager:setStatus(playerColor, "No import is currently running.", "#CCCCCC")
        return
    end

    job.cancelled = true
    job.finished = true
    self.jobs[playerColor] = nil
    RequestScheduler:cancelTag(job.tag)
    self:cleanupSpawned(job)

    UIManager:setBusy(playerColor, false)
    UIManager:setStatus(playerColor, "Import cancelled.", "#FFB45E")
    broadcast(playerColor, "Deck import cancelled.", "warning")
end

isSystemBusy = function()
    return ImportManager:anyActive() or RequestScheduler:isBusy()
end

-- ============================================================
--  Persistence and Lifecycle
-- ============================================================

local function restoreSavedData(savedData)
    if not CONFIG.importer.persistDrafts then return {} end

    local decoded = safeDecode(savedData or "")
    if type(decoded) ~= "table" or type(decoded.drafts) ~= "table" then return {} end

    local drafts = {}
    for _, color in ipairs(PLAYER_COLORS) do
        local draft = tostring(decoded.drafts[color] or "")
        if #draft > CONFIG.importer.maxInputCharacters then
            draft = draft:sub(1, CONFIG.importer.maxInputCharacters)
        end
        drafts[color] = draft
    end

    return drafts
end

function onSave()
    if not CONFIG.importer.persistDrafts or not UIManager then return "" end

    local drafts = {}
    for _, color in ipairs(PLAYER_COLORS) do
        local value = tostring(UIManager.drafts[color] or "")
        if value ~= "" then drafts[color] = value end
    end

    return safeEncode({
        schema = 2,
        version = SCRIPT_VERSION,
        drafts = drafts,
    }) or ""
end

function onLoad(savedData)
    local guidSeed = tonumber(self.getGUID(), 16) or 0
    math.randomseed(os.time() + guidSeed)

    local drafts = restoreSavedData(savedData)
    UIManager:initialize(self, drafts)

    pcall(function() self.clearButtons() end)
    self.createButton({
        click_function = "onImporterClicked",
        function_owner = self,
        position = { 0, 0.1, 0 },
        height = 800,
        width = 1000,
        color = { 1, 1, 1, 0 },
        tooltip = "MTG Deck Importer v" .. SCRIPT_VERSION .. " - Click to import a deck list",
    })

    AutoUpdater:run(self)
    logMessage("info", "Loaded successfully.")
end

function onDestroy()
    if UIManager then UIManager:remove() end
end

function onImporterClicked(_, playerColor)
    if not playerColor or playerColor == "" then return end
    UIManager:show(playerColor)
end

-- Optional callable function for a scripted button/context action.
function checkForImporterUpdate(_, playerColor)
    AutoUpdater:checkForUpdate(playerColor)
end

function noop() end
