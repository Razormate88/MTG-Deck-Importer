-- ============================================================
--  MTG Deck Importer
--  Parses deck lists and fetches cards from Scryfall API.
--  Compatible with MTG Booster Box card generation system
--  and MTG Deck Box DFC transform support.
-- ============================================================

local AutoUpdater = {
    name = "Razormate's MTG Deck Importer",
    version = "1.0.0",
    versionUrl = "https://raw.githubusercontent.com/Razormate88/MTG-Deck-Importer/refs/heads/main/MTG-Deck-Importer.ver",
    scriptUrl = "https://raw.githubusercontent.com/Razormate88/MTG-Deck-Importer/refs/heads/main/MTG-Deck-Importer.lua",
    debug = false,

    run = function(self, host)
        self.host = host
        if not self.host then
            self:error("host not set")
            return
        end
        self:checkForUpdate()
    end,

    checkForUpdate = function(self)
        WebRequest.get(self.versionUrl, function(request)
            if request.response_code ~= 200 then
                self:error("Failed to check version (" .. tostring(request.response_code) .. ": " .. tostring(request.error) .. ")")
                return
            end

            local remoteVersion = (request.text or ""):match("[^\r\n]+") or ""
            remoteVersion = remoteVersion:gsub("^%s+", ""):gsub("%s+$", "")

            if remoteVersion ~= "" and self:isNewerVersion(remoteVersion) then
                self:fetchNewScript(remoteVersion)
            end
        end)
    end,

    isNewerVersion = function(self, remoteVersion)
        local function splitVersion(v)
            local parts = {}
            for num in tostring(v or ""):gmatch("(%d+)") do
                table.insert(parts, tonumber(num) or 0)
            end
            return parts
        end

        local remoteParts = splitVersion(remoteVersion)
        local localParts = splitVersion(self.version)
        local maxLen = math.max(#remoteParts, #localParts)

        for i = 1, maxLen do
            local rv = remoteParts[i] or 0
            local lv = localParts[i] or 0
            if rv > lv then return true end
            if rv < lv then return false end
        end

        return false
    end,

    fetchNewScript = function(self, newVersion)
        WebRequest.get(self.scriptUrl, function(request)
            if request.response_code ~= 200 then
                self:error("Failed to fetch new script (" .. tostring(request.response_code) .. ": " .. tostring(request.error) .. ")")
                return
            end

            local newScript = request.text or ""
            if newScript == "" then
                self:error("New script is empty")
                return
            end

            self.host.setLuaScript(newScript)
            self:print("Updated to version " .. tostring(newVersion))

            Wait.condition(function()
                if self.host then
                    self.host.reload()
                end
            end, function()
                return not self.host or self.host.resting
            end)
        end)
    end,

    print = function(self, message)
        print(self.name .. ": " .. tostring(message))
    end,

    error = function(self, message)
        if self.debug then
            error(self.name .. ": " .. tostring(message))
        else
            print(self.name .. " ERROR: " .. tostring(message))
        end
    end,
}


-- ============================================================
--  Configuration
-- ============================================================

local config = {
    backURL = 'https://steamusercontent-a.akamaihd.net/ugc/1647720103762682461/35EF6E87970E2A5D6581E7D96A99F8A575B7A15F/',
    apiCollectionURL = 'https://api.scryfall.com/cards/collection',
    apiNamedURL = 'https://api.scryfall.com/cards/named?fuzzy=',
    batchSize = 75,
    requestSpacingSeconds = 0.15,
    imageQuality = 'large',
}

-- Per-player import state
local importState = {}


-- ============================================================
--  Utility Helpers
-- ============================================================

local function trim(s)
    return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function safeUpper(value)
    return string.upper(tostring(value or ""))
end

local function safeDecode(text)
    if not text or text == "" then return nil end
    local ok, decoded = pcall(JSON.decode, text)
    if ok then return decoded end
    return nil
end

local function makeHeaders()
    return {
        ["User-Agent"] = "Razormate MTG Deck Importer",
        ["Accept"] = "application/json",
        ["Content-Type"] = "application/json",
    }
end


-- ============================================================
--  Card Data Builder
--  Mirrors PackBuilder from MTG Booster Boxes exactly so cards
--  are compatible with MTG Deck Box DFC transform (T button).
-- ============================================================

local CardBuilder = {}

CardBuilder.formattedName = function(face, typeSuffix)
    return string.format(
        '%s\n%s CMC %s%s',
        (face.name or ""):gsub('"', ''),
        face.type_line or "",
        tostring(face.cmc or 0),
        typeSuffix and (" " .. typeSuffix) or ""
    ):gsub('%s+$', '')
end

CardBuilder.getCardOracleText = function(cardFace)
    local pt = ""
    if cardFace.power then
        pt = '\n[b]' .. cardFace.power .. '/' .. cardFace.toughness .. '[/b]'
    elseif cardFace.loyalty then
        pt = '\n[b]' .. tostring(cardFace.loyalty) .. '[/b]'
    end
    return (cardFace.oracle_text or "") .. pt
end

CardBuilder.createCardData = function(card, cardIndex)
    if not card or not card.name then
        return nil
    end

    local imageQuality = config.imageQuality
    local cacheBuster = (card.image_status ~= 'highres_scan') and ('?' .. os.date("%Y%m%d")) or ""

    local cardName, cardOracle, faceURL, dfcBackURL, dfcBackName, dfcBackDesc

    if card.card_faces then
        if card.image_uris then
            -- Flip / adventure / split — single image, multiple faces
            cardName = CardBuilder.formattedName(card.card_faces[1])
            cardOracle = ""
            for i, face in ipairs(card.card_faces) do
                cardOracle = cardOracle .. CardBuilder.formattedName(face) .. '\n' .. CardBuilder.getCardOracleText(face)
                if i < #card.card_faces then cardOracle = cardOracle .. '\n' end
            end
            faceURL = card.image_uris.normal:gsub('%?.*', ''):gsub('normal', imageQuality) .. cacheBuster
        else
            -- True double-faced (transform / modal DFC) — two separate images.
            -- Back face URL/name/desc stored in Memo for the Deck Box T button.
            local face = card.card_faces[1]
            local back = card.card_faces[2]
            cardName    = CardBuilder.formattedName(face, 'DFC')
            cardOracle  = CardBuilder.getCardOracleText(face)
            faceURL     = face.image_uris.normal:gsub('%?.*', ''):gsub('normal', imageQuality) .. cacheBuster
            dfcBackURL  = back.image_uris.normal:gsub('%?.*', ''):gsub('normal', imageQuality) .. cacheBuster
            dfcBackName = CardBuilder.formattedName(back, 'DFC')
            dfcBackDesc = CardBuilder.getCardOracleText(back)
        end
    else
        -- Normal single-faced card
        cardName   = CardBuilder.formattedName(card)
        cardOracle = CardBuilder.getCardOracleText(card)
        faceURL    = card.image_uris.normal:gsub('%?.*', ''):gsub('normal', imageQuality) .. cacheBuster
    end

    -- Memo format matches Booster Boxes exactly:
    --   Normal:  oracle_id
    --   DFC:     oracle_id|BFACE=url|BNAME=backName|BDESC=backOracleText
    local memo = dfcBackURL
        and ((card.oracle_id or "")
            .. "|BFACE=" .. dfcBackURL
            .. "|BNAME=" .. dfcBackName
            .. "|BDESC=" .. dfcBackDesc)
        or  (card.oracle_id or "")

    return {
        Transform   = { posX=0, posY=0, posZ=0, rotX=0, rotY=0, rotZ=0, scaleX=1, scaleY=1, scaleZ=1 },
        Name        = "Card",
        Nickname    = cardName,
        Description = cardOracle,
        Memo        = memo,
        CardID      = cardIndex * 100,
        CustomDeck  = {
            [cardIndex] = {
                FaceURL = faceURL, BackURL = config.backURL,
                NumWidth = 1, NumHeight = 1,
                Type = 0, BackIsHidden = true, UniqueBack = false,
            }
        }
    }
end


-- ============================================================
--  Deck List Parser
--  Supports: simple, .dec, Arena, MTGO formats
--  Sections: Sideboard, Commander, Companion, Maybeboard
-- ============================================================

local DeckParser = {}

-- Normalize a card name for matching (lowercase, front face only for DFC)
DeckParser.normalizeName = function(name)
    local frontName = name:match("^(.-)%s*//%s*") or name
    return trim(frontName):lower()
end

-- Parse a single card line into {name, set, collector_number, count}
DeckParser.parseCardLine = function(line)
    line = trim(line)
    if line == "" then return nil end

    local count, set, collectorNum, name

    -- Format 1: Arena — "4 Lightning Bolt (M10) 146"
    count, name, set, collectorNum = line:match("^(%d+)x?%s+(.+)%s+%((%w+)%)%s+(%d+[a-z]*)$")
    if count and name then
        return { name = trim(name), set = safeUpper(set), collector_number = collectorNum, count = tonumber(count) }
    end

    -- Format 1b: Arena without collector number — "4 Lightning Bolt (M10)"
    count, name, set = line:match("^(%d+)x?%s+(.+)%s+%((%w+)%)$")
    if count and name then
        return { name = trim(name), set = safeUpper(set), collector_number = nil, count = tonumber(count) }
    end

    -- Format 2: .dec — "4 [M10] Lightning Bolt"
    count, set, name = line:match("^(%d+)x?%s+%[(%w+)%]%s+(.+)$")
    if count and name then
        return { name = trim(name), set = safeUpper(set), collector_number = nil, count = tonumber(count) }
    end

    -- Format 3: SB: prefix — "SB: 4 Lightning Bolt"
    -- Returns the entry with a special _sideboard flag
    local sbLine = line:match("^[Ss][Bb]:%s*(.+)$")
    if sbLine then
        local entry = DeckParser.parseCardLine(sbLine)
        if entry then
            entry._sideboard = true
            return entry
        end
    end

    -- Format 4: Simple — "4 Lightning Bolt" or "4x Lightning Bolt"
    count, name = line:match("^(%d+)x?%s+(.+)$")
    if count and name then
        return { name = trim(name), set = nil, collector_number = nil, count = tonumber(count) }
    end

    -- Format 5: Name only — "Lightning Bolt" (count defaults to 1)
    -- Only if line doesn't look like a section header
    if not line:match("^[Ss]ideboard") and not line:match("^[Cc]ommander")
       and not line:match("^[Cc]ompanion") and not line:match("^[Mm]aybe") then
        return { name = trim(line), set = nil, collector_number = nil, count = 1 }
    end

    return nil
end

-- Parse a full deck list text into sections
-- Returns { main = {entries}, sideboard = {entries}, commander = {entries}, companion = {entries} }
DeckParser.parse = function(text)
    local sections = {
        main = {},
        sideboard = {},
        commander = {},
        companion = {},
    }
    local currentSection = "main"
    local hasMainCards = false

    for line in (text or ""):gmatch("[^\r\n]+") do
        line = trim(line)

        if line == "" then
            -- Blank line: in Arena format, first blank after main cards = sideboard
            if hasMainCards and currentSection == "main" then
                currentSection = "sideboard"
            end
        elseif line:match("^//") then
            -- Comment line — check for section markers
            local marker = line:match("^//%s*(.+)$")
            if marker then
                local markerLower = marker:lower()
                if markerLower:match("sideboard") then
                    currentSection = "sideboard"
                elseif markerLower:match("commander") then
                    currentSection = "commander"
                elseif markerLower:match("companion") then
                    currentSection = "companion"
                elseif markerLower:match("maybe") then
                    currentSection = "maybeboard"
                end
            end
            -- Skip comment lines (don't parse as cards)
        elseif line:lower():match("^sideboard") then
            currentSection = "sideboard"
        elseif line:lower():match("^commander") then
            currentSection = "commander"
        elseif line:lower():match("^companion") then
            currentSection = "companion"
        elseif line:lower():match("^maybeboard") or line:lower():match("^maybe") then
            currentSection = "maybeboard"
        elseif line:lower():match("^deck$") or line:lower():match("^mainboard") or line:lower():match("^main deck") then
            currentSection = "main"
        else
            local entry = DeckParser.parseCardLine(line)
            if entry then
                -- SB: prefix overrides current section
                local targetSection = entry._sideboard and "sideboard" or currentSection
                entry._sideboard = nil

                -- Skip maybeboard cards (don't import them)
                if targetSection ~= "maybeboard" then
                    if sections[targetSection] then
                        table.insert(sections[targetSection], entry)
                    else
                        table.insert(sections.main, entry)
                    end
                end

                if targetSection == "main" and not hasMainCards then
                    hasMainCards = true
                end
            end
        end
    end

    return sections
end


-- ============================================================
--  Scryfall Collection Fetcher
--  Batches card lookups via /cards/collection (75 per request)
-- ============================================================

local ScryfallFetcher = {}

-- Build a Scryfall identifier object from a parsed entry
ScryfallFetcher.buildIdentifier = function(entry)
    if entry.set and entry.collector_number then
        return { set = string.lower(entry.set), collector_number = tostring(entry.collector_number) }
    elseif entry.set then
        return { name = entry.name, set = string.lower(entry.set) }
    else
        return { name = entry.name }
    end
end

-- Build a lookup key from an entry for matching against Scryfall responses
ScryfallFetcher.entryKey = function(entry)
    if entry.set and entry.collector_number then
        return string.lower(entry.set) .. ":" .. tostring(entry.collector_number)
    elseif entry.set then
        return DeckParser.normalizeName(entry.name) .. "@" .. string.lower(entry.set)
    else
        return DeckParser.normalizeName(entry.name)
    end
end

-- Build a lookup key from a Scryfall card response
ScryfallFetcher.cardKey = function(card)
    -- Try set+collector_number first (most specific)
    local setCode = string.lower(card.set or "")
    local collNum = tostring(card.collector_number or "")
    return setCode .. ":" .. collNum
end

ScryfallFetcher.cardNameKey = function(card)
    local name = card.name or ""
    local setCode = string.lower(card.set or "")
    return DeckParser.normalizeName(name) .. "@" .. setCode
end

ScryfallFetcher.cardSimpleKey = function(card)
    return DeckParser.normalizeName(card.name or "")
end

-- Deduplicate entries: group by unique card identity, sum counts
-- Returns { uniqueEntries = {}, countMap = {} }
ScryfallFetcher.deduplicateEntries = function(entries)
    local uniqueMap = {}    -- key -> entry
    local countMap = {}     -- key -> total count
    local orderKeys = {}    -- preserve insertion order

    for _, entry in ipairs(entries) do
        local key = ScryfallFetcher.entryKey(entry)
        if uniqueMap[key] then
            countMap[key] = countMap[key] + entry.count
        else
            uniqueMap[key] = entry
            countMap[key] = entry.count
            table.insert(orderKeys, key)
        end
    end

    local uniqueEntries = {}
    for _, key in ipairs(orderKeys) do
        table.insert(uniqueEntries, uniqueMap[key])
    end

    return uniqueEntries, countMap
end

-- Fetch a batch of cards from the collection API
-- identifiers: array of Scryfall identifier objects
-- callback: function(foundCards, notFoundIdentifiers)
ScryfallFetcher.fetchBatch = function(identifiers, callback)
    local body = JSON.encode({ identifiers = identifiers })

    WebRequest.custom(config.apiCollectionURL, 'POST', true, body, makeHeaders(), function(request)
        if request.response_code ~= 200 then
            callback({}, identifiers)
            return
        end

        local parsed = safeDecode(request.text or "")
        if not parsed then
            callback({}, identifiers)
            return
        end

        callback(parsed.data or {}, parsed.not_found or {})
    end)
end

-- Fetch all entries for a section in batches
-- entries: parsed card entries (already deduplicated)
-- callback: function(cardMap) where cardMap is key -> scryfallCard
ScryfallFetcher.fetchAll = function(entries, playerColor, sectionName, callback)
    if #entries == 0 then
        callback({})
        return
    end

    local cardMap = {}      -- entryKey -> scryfall card object
    local notFoundNames = {}

    -- Build identifiers and batch them
    local allIdentifiers = {}
    local identifierToKey = {}

    for _, entry in ipairs(entries) do
        local identifier = ScryfallFetcher.buildIdentifier(entry)
        table.insert(allIdentifiers, identifier)
        -- Store both possible keys for matching later
        identifierToKey[#allIdentifiers] = ScryfallFetcher.entryKey(entry)
    end

    -- Split into batches of config.batchSize
    local batches = {}
    local batchKeys = {}
    for i = 1, #allIdentifiers, config.batchSize do
        local batch = {}
        local keys = {}
        for j = i, math.min(i + config.batchSize - 1, #allIdentifiers) do
            table.insert(batch, allIdentifiers[j])
            table.insert(keys, identifierToKey[j])
        end
        table.insert(batches, batch)
        table.insert(batchKeys, keys)
    end

    local batchesCompleted = 0
    local totalBatches = #batches

    local function processBatch(batchIndex)
        if batchIndex > totalBatches then
            -- All batches done
            if #notFoundNames > 0 then
                local notFoundStr = table.concat(notFoundNames, ", ")
                if #notFoundStr > 200 then
                    notFoundStr = notFoundStr:sub(1, 197) .. "..."
                end
                broadcastToColor(sectionName .. ": Cards not found: " .. notFoundStr, playerColor, {1, 0.6, 0.2})
            end
            callback(cardMap)
            return
        end

        local currentBatch = batches[batchIndex]
        local currentKeys = batchKeys[batchIndex]

        if totalBatches > 1 then
            broadcastToColor(sectionName .. ": Fetching batch " .. batchIndex .. "/" .. totalBatches .. "...", playerColor, {1, 1, 0.4})
        end

        ScryfallFetcher.fetchBatch(currentBatch, function(foundCards, notFound)
            -- Build lookup tables from found cards
            local bySetNum = {}     -- "set:num" -> card
            local byNameSet = {}    -- "name@set" -> card
            local byName = {}       -- "name" -> card

            for _, card in ipairs(foundCards) do
                bySetNum[ScryfallFetcher.cardKey(card)] = card
                byNameSet[ScryfallFetcher.cardNameKey(card)] = card
                byName[ScryfallFetcher.cardSimpleKey(card)] = card
            end

            -- Match fetched cards to our entries
            for idx, key in ipairs(currentKeys) do
                if not cardMap[key] then
                    -- Try matching by the entry's key format
                    local entry = entries[((batchIndex - 1) * config.batchSize) + idx]
                    if entry then
                        local matched = nil
                        if entry.set and entry.collector_number then
                            matched = bySetNum[key]
                        end
                        if not matched and entry.set then
                            matched = byNameSet[DeckParser.normalizeName(entry.name) .. "@" .. string.lower(entry.set)]
                        end
                        if not matched then
                            matched = byName[DeckParser.normalizeName(entry.name)]
                        end

                        if matched then
                            cardMap[key] = matched
                        end
                    end
                end
            end

            -- Track not-found cards
            for _, nf in ipairs(notFound) do
                table.insert(notFoundNames, nf.name or nf.collector_number or "unknown")
            end

            batchesCompleted = batchesCompleted + 1

            -- Schedule next batch with delay for rate limiting
            Wait.time(function()
                processBatch(batchIndex + 1)
            end, config.requestSpacingSeconds)
        end)
    end

    processBatch(1)
end


-- ============================================================
--  Deck Spawner
--  Builds TTS Deck objects and spawns them near the player
-- ============================================================

local DeckSpawner = {}

-- Build a TTS Deck from resolved card data
-- entries: original parsed entries (with counts)
-- cardMap: entryKey -> scryfall card object
-- deckName: display name for the deck
-- Returns a TTS-ready object data table, or nil if no cards
DeckSpawner.buildDeck = function(entries, countMap, cardMap, deckName)
    local deck = {
        Transform = { posX=0, posY=0, posZ=0, rotX=0, rotY=180, rotZ=0, scaleX=1, scaleY=1, scaleZ=1 },
        Name = "Deck",
        Nickname = deckName,
        DeckIDs = {},
        CustomDeck = {},
        ContainedObjects = {},
    }

    local cardIndex = 0

    for _, entry in ipairs(entries) do
        local key = ScryfallFetcher.entryKey(entry)
        local scryfallCard = cardMap[key]
        local copies = countMap[key] or entry.count or 1

        if scryfallCard then
            for _ = 1, copies do
                cardIndex = cardIndex + 1
                local cardData = CardBuilder.createCardData(scryfallCard, cardIndex)
                if cardData then
                    deck.ContainedObjects[cardIndex] = cardData
                    deck.DeckIDs[cardIndex] = cardData.CardID
                    deck.CustomDeck[cardIndex] = cardData.CustomDeck[cardIndex]
                end
            end
        end
    end

    local count = #deck.ContainedObjects
    if count == 0 then
        return nil
    elseif count == 1 then
        -- TTS rejects a Deck with only 1 card — return the card directly
        return deck.ContainedObjects[1]
    else
        return deck
    end
end

-- Spawn a TTS object at a position
DeckSpawner.spawnAt = function(objectData, position)
    if not objectData then return end

    -- Set position in the transform
    objectData.Transform = objectData.Transform or {}
    objectData.Transform.posX = position.x or position[1] or 0
    objectData.Transform.posY = position.y or position[2] or 2
    objectData.Transform.posZ = position.z or position[3] or 0

    spawnObjectData({ data = objectData })
end

-- Spawn all sections of a parsed deck near the player
DeckSpawner.spawnImportedDeck = function(sections, cardMaps, countMaps, playerColor, deckLabel)
    local player = Player[playerColor]
    if not player then
        broadcastToColor("Could not find player.", playerColor, {1, 0.3, 0.3})
        return
    end

    local hand = player.getHandTransform(1)
    if not hand then
        broadcastToColor("You need to take a seat for your deck to be imported.", playerColor, {1, 0.3, 0.3})
        return
    end

    local basePos = hand.position + hand.forward * 5
    local rightDir = hand.right or Vector(1, 0, 0)
    local spawnY = basePos.y + 2

    local label = deckLabel or "Imported Deck"

    -- Main deck
    if #sections.main > 0 and cardMaps.main then
        local mainDeck = DeckSpawner.buildDeck(sections.main, countMaps.main, cardMaps.main, label)
        if mainDeck then
            local mainPos = Vector(basePos.x, spawnY, basePos.z)
            DeckSpawner.spawnAt(mainDeck, mainPos)
            local mainCount = 0
            for _, e in ipairs(sections.main) do mainCount = mainCount + e.count end
            broadcastToColor("Main deck spawned (" .. mainCount .. " cards).", playerColor, {0.3, 1, 0.3})
        end
    end

    -- Sideboard
    if #sections.sideboard > 0 and cardMaps.sideboard then
        local sideDeck = DeckSpawner.buildDeck(sections.sideboard, countMaps.sideboard, cardMaps.sideboard, label .. " - Sideboard")
        if sideDeck then
            local sidePos = basePos + rightDir * 4
            sidePos.y = spawnY
            DeckSpawner.spawnAt(sideDeck, sidePos)
            local sideCount = 0
            for _, e in ipairs(sections.sideboard) do sideCount = sideCount + e.count end
            broadcastToColor("Sideboard spawned (" .. sideCount .. " cards).", playerColor, {0.3, 1, 0.3})
        end
    end

    -- Commander
    if #sections.commander > 0 and cardMaps.commander then
        local cmdDeck = DeckSpawner.buildDeck(sections.commander, countMaps.commander, cardMaps.commander, label .. " - Commander")
        if cmdDeck then
            local cmdPos = basePos + rightDir * 8
            cmdPos.y = spawnY
            DeckSpawner.spawnAt(cmdDeck, cmdPos)
            broadcastToColor("Commander spawned.", playerColor, {0.3, 1, 0.3})
        end
    end

    -- Companion
    if #sections.companion > 0 and cardMaps.companion then
        local compDeck = DeckSpawner.buildDeck(sections.companion, countMaps.companion, cardMaps.companion, label .. " - Companion")
        if compDeck then
            local compPos = basePos + rightDir * 12
            compPos.y = spawnY
            DeckSpawner.spawnAt(compDeck, compPos)
            broadcastToColor("Companion spawned.", playerColor, {0.3, 1, 0.3})
        end
    end
end


-- ============================================================
--  Import Orchestrator
--  Coordinates parsing, fetching, and spawning
-- ============================================================

local function startImport(deckText, playerColor)
    if not deckText or trim(deckText) == "" then
        broadcastToColor("Please paste a deck list first.", playerColor, {1, 0.3, 0.3})
        return
    end

    -- Prevent concurrent imports per player
    if importState[playerColor] then
        broadcastToColor("An import is already in progress. Please wait.", playerColor, {1, 0.6, 0.2})
        return
    end
    importState[playerColor] = true

    broadcastToColor("Parsing deck list...", playerColor, {1, 1, 0.4})

    local sections = DeckParser.parse(deckText)

    -- Count total cards
    local totalCards = 0
    local sectionNames = {"main", "sideboard", "commander", "companion"}
    for _, sName in ipairs(sectionNames) do
        for _, entry in ipairs(sections[sName]) do
            totalCards = totalCards + entry.count
        end
    end

    if totalCards == 0 then
        broadcastToColor("No cards found in the deck list. Check your format.", playerColor, {1, 0.3, 0.3})
        importState[playerColor] = nil
        return
    end

    -- Count unique cards per section
    local uniqueCounts = {}
    for _, sName in ipairs(sectionNames) do
        local deduped = ScryfallFetcher.deduplicateEntries(sections[sName])
        uniqueCounts[sName] = #deduped
    end

    local totalUnique = 0
    for _, c in pairs(uniqueCounts) do totalUnique = totalUnique + c end

    broadcastToColor("Found " .. totalCards .. " cards (" .. totalUnique .. " unique). Fetching from Scryfall...", playerColor, {1, 1, 0.4})

    -- Fetch each section
    local cardMaps = {}
    local countMaps = {}
    local dedupedSections = {}
    local sectionsToFetch = {}

    for _, sName in ipairs(sectionNames) do
        if #sections[sName] > 0 then
            local deduped, cMap = ScryfallFetcher.deduplicateEntries(sections[sName])
            dedupedSections[sName] = deduped
            countMaps[sName] = cMap
            table.insert(sectionsToFetch, sName)
        end
    end

    local sectionsCompleted = 0
    local totalSections = #sectionsToFetch

    local function onSectionComplete(sName, cMap)
        cardMaps[sName] = cMap
        sectionsCompleted = sectionsCompleted + 1

        if sectionsCompleted >= totalSections then
            -- All sections fetched — build and spawn
            broadcastToColor("Building deck objects...", playerColor, {1, 1, 0.4})

            -- Reconstruct original (non-deduped) sections for buildDeck using deduped entries
            -- buildDeck iterates unique entries and uses countMap for copies
            local buildSections = { main = {}, sideboard = {}, commander = {}, companion = {} }
            for _, sn in ipairs(sectionNames) do
                buildSections[sn] = dedupedSections[sn] or {}
            end

            DeckSpawner.spawnImportedDeck(buildSections, cardMaps, countMaps, playerColor, "Imported Deck")
            importState[playerColor] = nil

            broadcastToColor("Deck import complete!", playerColor, {0.3, 1, 0.3})
        end
    end

    -- Fetch sections sequentially to respect Scryfall rate limits
    local function fetchNextSection(index)
        if index > totalSections then return end

        local sName = sectionsToFetch[index]
        local displayName = sName:sub(1, 1):upper() .. sName:sub(2)

        ScryfallFetcher.fetchAll(dedupedSections[sName], playerColor, displayName, function(cMap)
            onSectionComplete(sName, cMap)
            Wait.time(function()
                fetchNextSection(index + 1)
            end, config.requestSpacingSeconds)
        end)
    end

    fetchNextSection(1)
end


-- ============================================================
--  XML UI System
--  Screen-space draggable panel per player color
-- ============================================================

local uiBuilt = {}     -- color -> true if UI panel exists
local deckText = {}     -- color -> current text in input field

local function getUIPanelId(color)
    return "deck-import-" .. color
end

local function getUIInputId(color)
    return color .. "-deck-input"
end

local function getUIStatusId(color)
    return color .. "-deck-status"
end

local function showUI(color)
    UI.setAttribute(getUIPanelId(color), "active", "true")
end

local function hideUI(color)
    UI.setAttribute(getUIPanelId(color), "active", "false")
end

local function setUIStatus(color, text, hexColor)
    UI.setAttribute(getUIStatusId(color), "text", text or "")
    UI.setAttribute(getUIStatusId(color), "color", hexColor or "#FFFFFF")
end

local function buildUIForPlayer(color)
    if uiBuilt[color] then
        showUI(color)
        return
    end

    -- Register callbacks
    local closeCallbackName = color .. "_deck_close"
    local inputCallbackName = color .. "_deck_input"
    local importCallbackName = color .. "_deck_import"
    local clearCallbackName = color .. "_deck_clear"

    _G[closeCallbackName] = function()
        hideUI(color)
    end

    _G[inputCallbackName] = function(_, text, _)
        deckText[color] = text
    end

    -- Live capture as the user types (onValueChanged fires per keystroke/paste)
    local inputLiveCallbackName = color .. "_deck_input_live"
    _G[inputLiveCallbackName] = function(_, text, _)
        deckText[color] = text
    end

    _G[importCallbackName] = function()
        local text = deckText[color] or ""
        if trim(text) == "" then
            setUIStatus(color, "Please paste a deck list first.", "#FF6666")
            return
        end
        setUIStatus(color, "Importing...", "#FFCC00")
        hideUI(color)
        startImport(text, color)
    end

    _G[clearCallbackName] = function()
        deckText[color] = ""
        local inputId = getUIInputId(color)
        UI.setValue(inputId, "")
        UI.setAttribute(inputId, "text", "")
        setUIStatus(color, "", "#FFFFFF")
    end

    -- Build raw XML string — TTS reliably respects color attributes in raw XML
    -- whereas the Lua table API silently drops them on certain elements.
    local guid = self.getGUID()
    local panelId = getUIPanelId(color)
    local inputId = getUIInputId(color)
    local statusId = getUIStatusId(color)

    -- TTS Panel does NOT render background colors. VerticalLayout DOES.
    -- Outer Panel handles dragging/visibility; inner VerticalLayout provides
    -- the dark background; inner Panel holds absolutely-positioned children.
    local xmlStr = [[
<Panel id="]] .. panelId .. [["
       width="620" height="580"
       visibility="]] .. color .. [["
       allowDragging="true"
       returnToOriginalPositionWhenReleased="false"
       active="true">

  <VerticalLayout rectAlignment="MiddleCenter" width="620" height="580"
                  color="rgba(18,18,22,0.97)"
                  padding="0 0 0 0"
                  childForceExpandWidth="false"
                  childForceExpandHeight="false">

    <Panel minWidth="620" minHeight="580" preferredWidth="620" preferredHeight="580"
           flexibleWidth="0" flexibleHeight="0">

      <!-- Top accent bar -->
      <VerticalLayout rectAlignment="UpperLeft" offsetXY="0 0" width="620" height="4"
                      color="rgba(80,160,80,0.9)" padding="0 0 0 0" />

      <!-- Title -->
      <Text text="MTG Deck Importer" fontSize="24" fontStyle="Bold" color="#E0E0E0"
            alignment="MiddleLeft" rectAlignment="UpperLeft"
            offsetXY="20 -14" width="400" height="36" />

      <!-- Version -->
      <Text text="v]] .. AutoUpdater.version .. [["
            fontSize="14" color="#707070" alignment="MiddleLeft"
            rectAlignment="UpperLeft" offsetXY="240 -20" width="100" height="24" />

      <!-- Close button -->
      <Button onClick="]] .. guid .. "/" .. closeCallbackName .. [["
              text="X" fontSize="18" fontStyle="Bold"
              rectAlignment="UpperLeft" offsetXY="580 -10" width="30" height="30"
              colors="rgba(160,40,40,0.9)|rgba(220,60,60,1)|rgba(120,30,30,0.9)|rgba(80,20,20,0.5)"
              textColor="#DDDDDD" />

      <!-- Instructions label -->
      <Text text="Paste your deck list below:" fontSize="16" color="#AAAAAA"
            alignment="MiddleLeft" rectAlignment="UpperLeft"
            offsetXY="20 -54" width="300" height="22" />

      <!-- Format help tooltip -->
      <Text text="[?]" fontSize="16" color="#5588DD"
            alignment="MiddleLeft" rectAlignment="UpperLeft"
            offsetXY="320 -54" width="30" height="22"
            tooltipPosition="Left" tooltipBackgroundColor="rgb(0,0,0)"
            tooltip="Supported formats:&#10;1. Simple: 4 Lightning Bolt&#10;2. With x: 4x Lightning Bolt&#10;3. .dec: 1 [M10] Lightning Bolt&#10;4. Arena: 1 Lightning Bolt (M10) 146&#10;5. Name only: Lightning Bolt&#10;&#10;Section headers:&#10;  Sideboard / Commander / Companion&#10;  // Sideboard (comment-style)&#10;  SB: 4 Lightning Bolt (inline prefix)&#10;&#10;Blank line = sideboard separator (Arena).&#10;DFC: use front face name." />

      <!-- Input field background (VerticalLayout for dark bg) -->
      <VerticalLayout rectAlignment="UpperLeft" offsetXY="20 -82" width="580" height="368"
                      color="rgba(28,28,32,0.98)" padding="0 0 0 0"
                      childForceExpandWidth="true" childForceExpandHeight="true">
        <InputField id="]] .. inputId .. [["
                    onEndEdit="]] .. guid .. "/" .. inputCallbackName .. [["
                    onValueChanged="]] .. guid .. "/" .. inputLiveCallbackName .. [["
                    lineType="MultiLineNewline"
                    placeholder="4 Lightning Bolt&#10;4 Counterspell&#10;2 Treasure Map&#10;...&#10;&#10;Sideboard&#10;2 Negate"
                    fontSize="16"
                    colors="rgba(28,28,32,0.98)|rgba(32,32,38,1)|rgba(28,28,32,0.98)|rgba(22,22,26,0.6)"
                    textColor="#D0D0D0"
                    caretWidth="2"
                    caretColor="#88CC88"
                    selectionColor="rgba(80,140,80,0.4)" />
      </VerticalLayout>

      <!-- Status text -->
      <Text id="]] .. statusId .. [["
            text="" fontSize="15" color="#CCCCCC"
            alignment="MiddleLeft" rectAlignment="UpperLeft"
            offsetXY="20 -462" width="380" height="30" />

      <!-- Clear button -->
      <Button onClick="]] .. guid .. "/" .. clearCallbackName .. [["
              text="Clear" fontSize="16"
              rectAlignment="UpperLeft" offsetXY="410 -460" width="80" height="34"
              colors="rgba(55,55,60,0.95)|rgba(75,75,82,1)|rgba(45,45,50,0.95)|rgba(35,35,40,0.5)"
              textColor="#AAAAAA" />

      <!-- Import button -->
      <Button onClick="]] .. guid .. "/" .. importCallbackName .. [["
              text="IMPORT" fontSize="20" fontStyle="Bold"
              rectAlignment="UpperLeft" offsetXY="500 -456" width="100" height="40"
              colors="rgba(30,110,30,0.95)|rgba(40,150,40,1)|rgba(25,90,25,0.95)|rgba(20,60,20,0.5)"
              textColor="#DDFFDD" />

      <!-- Bottom info -->
      <Text text="Cards fetched from Scryfall API  |  Compatible with MTG Deck Box"
            fontSize="12" color="#555555" alignment="MiddleCenter"
            rectAlignment="UpperLeft" offsetXY="20 -505" width="580" height="20" />

      <!-- Keyboard hint -->
      <Text text="Tip: Paste with Ctrl+V, then click outside the text box before clicking Import."
            fontSize="12" color="#555555" alignment="MiddleCenter"
            rectAlignment="UpperLeft" offsetXY="20 -530" width="580" height="20" />

    </Panel>
  </VerticalLayout>
</Panel>
]]

    -- Append to existing global XML (preserve other UI elements)
    local existingXml = UI.getXml() or ""
    UI.setXml(existingXml .. xmlStr)

    uiBuilt[color] = true
end


-- ============================================================
--  TTS Lifecycle
-- ============================================================

function onLoad()
    AutoUpdater:run(self)

    -- Register a custom UI asset for background tinting.
    -- Any image works — we tint it dark so content doesn't matter.
    -- Merge with existing assets so we don't clobber other objects' assets.
    local existing = UI.getCustomAssets() or {}
    local hasAsset = false
    for _, a in ipairs(existing) do
        if a.name == "importer_bg" then hasAsset = true break end
    end
    if not hasAsset then
        table.insert(existing, {
            name = "importer_bg",
            url = "https://steamusercontent-a.akamaihd.net/ugc/1647720103762682461/35EF6E87970E2A5D6581E7D96A99F8A575B7A15F/",
        })
        UI.setCustomAssets(existing)
    end

    self.createButton({
        click_function = "onImporterClicked",
        function_owner = self,
        position = {0, 0.1, 0},
        height = 800,
        width = 1000,
        color = {1, 1, 1, 0},
        tooltip = "MTG Deck Importer - Click to import a deck list",
    })
end

function onImporterClicked(_, color)
    buildUIForPlayer(color)
end

function noop() end
