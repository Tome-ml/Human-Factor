local View = require("menu/widgets")
local Page = require("menu/page")
local content = require("menu/content")
local life = require("core/session")
local helpers = require("core/helpers")
local UEHelpers = require("UEHelpers")
local categories = { "General", "SWAT", "Suspects", "Civilians", "Research" }
local headings = {
    enabled = "Behavior",
    learning = "Learning and memory",
    redTeam = "Fireteam responsibilities",
    navigation = "Movement",
    aggression = "Suspect behavior",
    compliance = "Civilian behavior",
}
local frequencies = { "Never", "Every mission", "Every five missions" }
local current, candidate, nextSearch, timer, unsaved
local draw, close, blocked
local lastError, waiting

local function read(command)
    local raw, values = assert(HFSettings(command)), {}
    local header, message = raw:match("^([^\n]*)\n?(.*)$")
    for key, value in header:gmatch("(%w+)=(%d+)") do
        values[key] = tonumber(value)
    end
    values.message = message ~= "" and message or header:gsub("%w+=%d+%s*", "")
    values.raw = raw
    return values
end

local function confirm(view, text, action)
    view.status = nil
    view:clear()
    view:text(text)
    view:toolbar({ { "Back", function() draw(view) end }, { "Confirm", action } })
    view:focus("Back")
end

local unavailable = "Research preferences are unavailable. Reopen Research to try again."

local function researchState(command)
    local status = helpers.attempt(read, command or "research")
    if not status or not status.epoch or not status.pending then return end
    for _, key in ipairs({
        "approved",
        "invite",
        "adult",
        "statistics",
        "experiments",
        "surveys",
        "participating",
        "busy",
        "key",
        "verifying",
        "muted",
        "archived",
        "online",
        "restore",
        "survey",
    }) do
        if status[key] ~= 0 and status[key] ~= 1 then return end
    end
    local rate = status.frequency
    if rate ~= 0 and rate ~= 1 and rate ~= 5 then return end
    if (rate > 0) ~= (status.surveys == 1) then return end
    if status.adult == 1 and status.key ~= 1 then return end
    if status.adult == 0 and status.statistics + status.experiments + status.surveys > 0 then
        return
    end
    return status
end

local function frequencyIndex(value)
    return value == 5 and 2 or value
end

local function notice(view, back)
    if view.kind == "invite" then
        view:present("Back", back)
    else
        view:clear()
    end
    for _, section in ipairs(content.notice) do
        view:heading(view.kind == "invite" and section.title:upper() or section.title)
        view:text(section.text)
    end
    if view.kind == "options" then
        view:toolbar({ { "Back", back } })
        view:focus("Back")
    end
end

local function enrollmentStatus(status)
    if not status then return unavailable end
    if status.participating == 1 then
        if status.unsupported == 1 then
            return "Enrollment verified. Research requires a supported game build."
        end
        if status.disabled == 1 then
            return "Enrollment verified. Research is paused while Human Factor is disabled."
        end
        return "Research active. Your choices apply to eligible missions."
    end
    if status.adult == 1 and status.verifying == 0 then
        return "Research is paused. " .. status.message
    end
    if status.message ~= "" then return status.message end
    return "Research is off."
end

local function consent(view, saved)
    local invited = view.kind == "invite"
    local adult, stats = saved.adult, saved.statistics
    local trials, frequency = saved.experiments, saved.frequency
    local note
    local function feedback(text)
        note:SetText(FText(text))
        view.scroll:ScrollWidgetIntoView(note, false, 0, 8)
    end
    local function cancel()
        if not invited then return draw(view) end
        local result = researchState("decline")
        if result and result.saved == 1 then return close(false) end
        feedback("Research is off. Could not save your decision. You can close this notice.")
        view.back = function() close(false) end
        view.host.btn_Cancel:SetButtonText(FText("Close"))
    end
    local function submit(all)
        if invited and blocked(view.menu, view.host) then return close(false, true) end
        if adult ~= 1 then
            return feedback("Confirm your age and agree to the research notice first.")
        end
        if not all and stats == 0 and frequency == 0 then
            if trials == 1 then
                return feedback("Experiments require mission statistics or surveys.")
            end
            if invited then return feedback("Choose a permission or select Decline.") end
            if saved.adult == 0 then
                return feedback("Choose a permission or cancel to stay out of the study.")
            end
            return feedback("Choose a permission or cancel. To leave, use Withdraw participation.")
        end
        local currentState = researchState()
        if not currentState or currentState.approved ~= 1 then return feedback(unavailable) end
        if
            currentState.epoch ~= saved.epoch
            or currentState.busy == 1
            or currentState.key ~= saved.key
            or currentState.frequency ~= saved.frequency
        then
            return feedback("Your research status changed. Reopen Research to review it.")
        end
        local command = ("consent 1 %d %d %d"):format(
            all and 1 or stats,
            all and 1 or trials,
            all and 5 or frequency
        )
        local result = researchState(command)
        if not result then
            return feedback("Could not confirm the save. Check Research in settings.")
        end
        if result.saved ~= 1 then
            return feedback(result.message ~= "" and result.message or unavailable)
        end
        if result.restore == 1 then life.restoreGameplay = true end
        draw(view, nil, result)
    end

    local function edit(returning)
        view.status = nil
        if invited then
            view:present("Decline", cancel)
            view:text(content.invitation)
        else
            view:clear()
            view:heading("Research permissions")
        end
        view:button("View Research Notice", function()
            notice(view, function() edit(true) end)
        end)
        view:row("I am at least 18 and agree to the research notice", nil, adult, function(n)
            adult = n
        end)
        view:row(
            "Share mission statistics",
            nil,
            stats,
            function(n) stats = n end,
            nil,
            "Share mission outcomes and timing, including interrupted attempts."
                .. " We record AI responses and officer activity under a random ID."
        )
        view:row(
            "Participate in controlled behavioral experiments",
            nil,
            trials,
            function(n) trials = n end,
            nil,
            "Selected missions use standard settings and alternate learning on and off."
                .. " Your saved settings stay intact. Requires statistics or surveys."
        )
        local survey, rate
        survey = view:row("Post-mission surveys", nil, frequency == 0 and 0 or 1, function(n)
            frequency = n
            view:setValue(rate, n)
        end, nil, "Rate AI behavior after eligible missions. You can skip any survey.")
        rate = view:row("Survey frequency", frequencies, frequencyIndex(frequency), function(n)
            frequency = n == 2 and 5 or n
            view:setValue(survey, n == 0 and 0 or 1)
        end, nil, "Choose how often to see a survey. Never turns surveys off.")
        if saved.adult == 1 then
            view:text(
                "Changing permissions stops collection now and clears pending submissions."
                    .. " New permissions apply after verification on the next eligible mission."
            )
        else
            view:text(
                "Accept All shares mission statistics and joins controlled experiments."
                    .. " Surveys appear every fifth eligible mission. Sharing starts after verification."
            )
        end
        note = view:text("")
        if saved.adult == 0 then
            view:button("Accept All", function() submit(true) end)
        end
        view:button("Save Preferences", function() submit(false) end)
        if not invited then view:toolbar({ { "Cancel", cancel } }) end
        if returning or not invited then view:focus("View Research Notice") end
    end
    edit()
end

local function details(view, page)
    view.status = nil
    view:clear()
    local status = researchState()
    if not status then return draw(view) end
    if page == "pending" then
        local i = math.min(view.record or 1, status.pending)
        view:text("Pending submissions  " .. i .. " / " .. status.pending)
        view:text(HFSettings("preview " .. math.max(0, i - 1)))
        if i > 1 then
            view:button("Previous", function()
                view.record = i - 1
                details(view, page)
            end)
        end
        if i < status.pending then
            view:button("Next", function()
                view.record = i + 1
                details(view, page)
            end)
        end
    elseif page == "preview" then
        view:text("What would I share?")
        view:text(
            "Surveys include your optional ratings, random IDs and version numbers."
                .. " Controlled missions include the condition and order."
                .. " You can send a survey without mission statistics."
        )
        view:text(
            "Mission statistics include the map, outcome, duration and settings."
                .. " We count encounters, responses, verified tasks and movement requests."
                .. " We compare predictions with later observations."
        )
        view:text("Choose Review beside Pending submissions to see what is waiting to upload.")
    else
        for _, section in ipairs(content.notice) do
            if page == section.page then
                view:heading(section.title)
                view:text(section.text)
            end
        end
    end
    view:toolbar({ { "Back", function() draw(view) end } })
    view:focus("Back")
end

local function research(view)
    local status = view.status or researchState()
    view.status = status or {}
    view:heading("Participation")
    view:text(enrollmentStatus(status))
    if not status then return end
    if status.participating == 1 and status.message ~= "" then view:text(status.message) end
    if status.adult == 1 then
        local function flag(enabled) return enabled == 1 and "On" or "Off" end
        view:text("Mission statistics  |  " .. flag(status.statistics))
        view:text("Controlled experiments  |  " .. flag(status.experiments))
        view:text("Surveys  |  " .. frequencies[frequencyIndex(status.frequency) + 1])
        if status.muted == 1 then
            view:text("Survey prompts are muted. Choose Stop surveys to revoke permission.")
        end
    end
    if status.approved == 1 and (status.key == 0 or status.adult == 1) then
        view:command("Research permissions", status.key == 0 and "Join" or "Review", function()
            local saved = researchState()
            if
                not saved
                or saved.approved ~= 1
                or saved.busy == 1
                or (saved.key == 1 and saved.adult ~= 1)
            then
                return draw(view, nil, saved)
            end
            consent(view, saved)
        end, status.busy == 1 and "A request is pending." or nil)
    end
    if status.approved == 1 and status.verifying == 1 then
        view:button("Retry verification", function() draw(view, nil, researchState("check")) end)
    elseif status.approved == 1 and status.online == 0 and status.busy == 0 then
        view:command("Research enrollment", "Check availability", function()
            confirm(
                view,
                "Contact research.tome.ml to check enrollment?"
                    .. " Cloudflare will process your IP address. No research record is sent.",
                function() draw(view, nil, researchState("check")) end
            )
        end)
    end
    local function action(label, command, prompt)
        view:button(label, function()
            confirm(view, prompt, function()
                local result = researchState(command)
                if result and result.restore == 1 then life.restoreGameplay = true end
                draw(view, nil, result)
            end)
        end)
    end
    for _, item in ipairs({
        { status.experiments, "Leave controlled experiments", "stopTrials" },
        { status.statistics, "Stop sharing mission statistics", "stopStats" },
        { math.max(status.surveys, status.muted), "Stop surveys", "stopSurveys" },
    }) do
        if status.busy == 0 and item[1] == 1 then
            action(item[2], item[3], "Stop now and clear pending submissions?")
        end
    end
    view:heading("Study information")
    view:button("View Research Notice", function()
        view.status = nil
        notice(view, function() draw(view) end)
    end)
    for _, item in ipairs({
        { "Preview collected data", "preview" },
        { "Research information", "information" },
        { "Privacy information", "privacy" },
    }) do
        view:command(item[1], "View", function() details(view, item[2]) end)
    end
    local hasKey = status.key == 1 or status.archived == 1
    if hasKey or status.pending > 0 then
        view:heading("Manage data")
    end
    if status.pending > 0 then
        view:command(
            "Pending submissions (" .. status.pending .. ")",
            "Review",
            function() details(view, "pending") end
        )
    end
    for _, item in ipairs({
        { "Clear pending submissions", "clear", "Remove unsent submissions from this computer?" },
        {
            "Withdraw participation",
            "withdraw",
            "Stop sharing now and cancel pending uploads?"
                .. " We keep submitted records until they expire.",
        },
        {
            "Request deletion of submitted data",
            "delete",
            "Stop sharing and permanently delete submitted records, including earlier studies?"
                .. " Keep local research data until deletion is confirmed.",
        },
        {
            "Delete local research data",
            "erase",
            "This removes the keys needed to authorize remote deletion."
                .. " Request remote deletion first and wait for confirmation."
                .. " Remove local data now?",
        },
    }) do
        if
            (item[2] == "clear" and status.pending > 0)
            or (item[2] == "withdraw" and status.key == 1)
            or ((item[2] == "delete" or item[2] == "erase") and hasKey)
        then
            action(table.unpack(item))
        end
    end
end

local function survey(view)
    view:text("Mission Feedback")
    view:text("Rate this mission for the Tome.ml study. You can skip any question.")
    local answers = { 0, 0, 0, 0, 0 }
    for i, question in ipairs(content.questions) do
        view:row(question[1], question[2], 0, function(value) answers[i] = value end)
    end
    local note = view:text("")
    view:button("Submit", function()
        local any = false
        for _, answer in ipairs(answers) do
            if answer > 0 and answer < 6 then any = true end
        end
        if not any then
            note:SetText(FText("Choose at least one rating."))
            return
        end
        if read("submit " .. table.concat(answers, " ")).survey == 1 then
            note:SetText(FText("Could not save this survey. Check pending submissions."))
            return
        end
        close(false)
    end)
    view:button("Skip", function() close(false) end)
    view:button("Don't ask again", function()
        HFSettings("never")
        close(false)
    end)
end

local function discard(view)
    unsaved = nil
    read("cancel")
    draw(view, "Changes discarded.")
end

local function options(view, initialMessage)
    local category = view.category or "General"
    view:tabs(categories, category, function(section)
        view.category = section
        draw(view)
    end)
    if category == "Research" then return research(view) end
    local values = read("get")
    unsaved = values.dirty == 1
    local rows = {}
    local notice = view:text("", view.footer)
    local function status(state, response)
        unsaved = state.dirty == 1
        local message = state.message
        if message == "" then
            message = response
                or (unsaved and "Unsaved changes" or "Changes take effect next mission.")
            if life.settings and life.settings.controlled == 1 and state.enabled == 1 then
                message = message .. " This experiment uses standard settings and assigns learning."
            end
        end
        notice:SetText(FText(message))
    end
    local function refresh(state, changed, response)
        for _, row in ipairs(content.pages[category]) do
            local key, label, choices, hint = table.unpack(row)
            local value = state[key]
            local tip = type(hint) == "table" and hint[value + 1] or hint
            local disabled = content.reason(state, key)
            if rows[key] then
                view:updateRow(rows[key], value, disabled, tip)
            else
                if headings[key] then view:heading(headings[key]) end
                rows[key] = view:row(label, choices, value, function(selected)
                    refresh(read("set " .. key .. " " .. selected), key)
                end, disabled, tip)
            end
            if changed == key then view.host.DescriptionText:SetText(FText(disabled or tip)) end
        end
        status(state, response)
    end
    refresh(values, nil, initialMessage)
    local function reset()
        refresh(read("reset " .. category))
    end
    local function resetAll()
        confirm(view, "Reset all gameplay settings, including Custom? Apply to save.", function()
            read("reset all")
            draw(view)
        end)
    end
    local function apply()
        local result = read("apply")
        if result.dirty == 0 and result.enabled == 0 then
            if life.settings and life.settings.enabled == 1 then life.restoreGameplay = true end
            status(result, "Runtime behavior disabled. The PAK stays active.")
        else
            status(
                result,
                result.dirty == 0 and "Applied. Changes take effect next mission." or nil
            )
        end
    end
    local function cancel()
        if unsaved then
            confirm(view, "Discard unsaved gameplay changes?", function() discard(view) end)
        else
            status(read("get"), "No changes to discard.")
        end
    end
    view:toolbar({
        { "Reset " .. category, reset },
        { "Reset all", resetAll },
        { "Cancel", cancel },
        { "Apply", apply },
    })
end

draw = function(view, response, status)
    if view.kind == "invite" then
        if not status then
            local saved = researchState()
            if not saved or saved.invite ~= 1 then return close(false) end
            return consent(view, saved)
        end
        view.status = status
        view:present("Close", function() close(false) end)
        view:text(enrollmentStatus(status))
        return
    end
    view:clear()
    view.status = status
    if view.kind == "survey" then return survey(view) end
    options(view, response)
end

local function recordScore()
    if not life.studying or not life.session then return end
    local world = UEHelpers.GetWorld()
    if helpers.worldKey(world) ~= life.current then return end
    local allowed, _, system = helpers.singlePlayer(world)
    if not allowed then return end
    if life.gameSeconds and system:GetGameTimeInSeconds(world) < life.gameSeconds - 0.01 then
        return
    end
    local scoring = world.GameState.ScoringManager
    if not scoring or not scoring:IsValid() then return end
    local failed, cleared = scoring.bCachedMissionFailed, scoring.bCachedHasClearedMission
    if type(failed) ~= "boolean" or type(cleared) ~= "boolean" then return end
    if not failed and not cleared then return end
    local result = failed == cleared and "scored" or failed and "failed" or "completed"
    local killed = helpers.attempt(function() return #world.GameState.KilledSWATCharacters end)
    local status = read("scored " .. result .. " " .. (killed or -1))
    life.measuring = nil
    if status.survey ~= 1 then life.studying = nil end
    return status.survey == 1
end

close = function(travel, superseded)
    if timer then helpers.attempt(CancelDelayedAction, timer) end
    timer = nil
    local view = current
    current, candidate, nextSearch = nil, nil, nil
    if view then
        helpers.attempt(view.remove, view, superseded)
        if superseded then return end
        if view.kind == "survey" and view.session == life.session and not life.studying then
            helpers.attempt(HFSettings, "skip")
        end
    end
    if travel and not superseded then
        helpers.attempt(recordScore)
        unsaved = nil
        helpers.attempt(HFSettings, "cancel")
    end
end

local function update(view)
    if not helpers.same(view.world, UEHelpers.GetWorld()) then return close(true) end
    if view.kind == "survey" and view.session ~= life.session then return close(false) end
    if view.kind == "invite" and view.cancel then return view:poll() end
    if not view:alive() then return close(false) end
    if view.kind == "options" and view:sync() then
        if view.confirmDraft then
            view.confirmDraft = nil
            confirm(view, "Discard your unsaved Human Factor changes?", function()
                discard(view)
            end)
        else
            draw(view)
        end
        return
    end
    view:poll()
end

local function check(ok, reason)
    if ok then return end
    if reason ~= lastError then
        print("[Human Factor] Menu unavailable / " .. tostring(reason) .. "\n")
        lastError = reason
    end
    close(false)
end

blocked = function(menu, own)
    local overlay = menu.MainMenuOverlay
    if overlay and overlay:IsValid() and overlay:IsVisible() then
        local active = overlay.WidgetStack:GetActiveWidget()
        if active and active:IsValid() and active:IsVisible() then return true end
    end
    for _, widget in ipairs(FindAllOf("CommonActivatableWidget") or {}) do
        if
            widget:IsValid()
            and not helpers.same(widget, own)
            and widget.bIsModal
            and widget:IsActivated()
            and widget:IsVisible()
        then
            return true
        end
    end
    for _, name in ipairs({
        "W_DLC_Acknowledgement_C",
        "W_CommanderMode_Acknowledgement_C",
        "W_QuickPlay_Acknowledgement_C",
        "W_InitialOptions_C",
        "W_ShaderCompilation_C",
        "W_CrossplayLobbyModal_C",
        "W_DifficultyModal_C",
        "W_StandardModal_C",
    }) do
        for _, widget in ipairs(FindAllOf(name) or {}) do
            if
                widget:IsValid()
                and not helpers.same(widget, own)
                and widget:IsInViewport()
                and widget:IsVisible()
            then
                return true
            end
        end
    end
    return false
end

local function waitFor(reason)
    if reason == waiting then return end
    waiting = reason
    print("[Human Factor] Menu / waiting for " .. reason .. "\n")
end

local function menuHost(world)
    -- MainMenuActor mounts the menu on a WidgetComponent and adds only its overlay to the viewport
    for _, actor in ipairs(FindAllOf("MainMenuActor_C") or {}) do
        if
            actor:IsValid()
            and not actor:HasAnyFlags(helpers.templates)
            and helpers.same(actor:GetWorld(), world)
        then
            local component = actor.Widget
            if component and component:IsValid() and component:IsVisible() then
                local menu = component:GetWidget()
                if menu and menu:IsValid() then return menu, component end
            end
        end
    end
    local wrapper = View.find("W_MainMenu_Wrapper_C")
    if wrapper then return wrapper.WidgetStack:GetActiveWidget() end
    return View.find("W_MainMenu_V3_C")
end

local function mainMenu(world)
    if not helpers.singlePlayer(world) then return waitFor("single player") end
    local menu, component = menuHost(world)
    if not menu or not menu:IsValid() then return waitFor("the main menu widget") end
    if not menu:IsA("/Script/ReadyOrNot.MainMenu_V3") then return waitFor("the main page") end
    if not menu:IsActivated() then return waitFor("menu activation") end
    if not menu:IsVisible() or not menu:GetIsEnabled() then
        return waitFor("the visible main menu")
    end
    -- LoginComplete tracks Epic Online Services, even when solo play is available
    local button = menu.SinglePlayerButton
    if
        menu.Searching
        or menu.MultiplayerActive
        or not button
        or not button:IsValid()
        or not button:IsVisible()
        or not button:GetIsEnabled()
    then
        return waitFor("single-player controls")
    end
    local surface = menu
    if component then
        surface = menu.MainMenuOverlay
        if not surface or not surface:IsValid() or not surface:IsInViewport() then
            return waitFor("the menu overlay")
        end
    end
    local owner = surface:GetOwningPlayer()
    if
        not owner
        or not owner:IsValid()
        or not owner:IsLocalPlayerController()
        or not helpers.same(owner:GetWorld(), world)
    then
        return waitFor("the local menu owner")
    end
    if blocked(menu) then return waitFor("the game dialog to close") end
    if
        menu:HasUserFocusedDescendants(owner)
        or menu:HasUserFocus(owner)
        or owner.bShowMouseCursor
        or (component and component.bReceiveHardwareInput)
    then
        waiting = nil
        return menu, owner
    end
    return waitFor("menu input")
end

local function search()
    if life.loading or not life.generation then return end
    if current and current.kind == "invite" and blocked(current.menu, current.host) then
        return close(false, true)
    end
    local status = current and current.status
    local surveyDue
    if life.studying or status then
        local result = status and researchState() or nil
        if status and status.raw ~= (result and result.raw) then
            if result or current.kind == "options" then
                draw(current, nil, result)
            else
                current.status = {}
                current:present("Close", function() close(false) end)
                current:text(unavailable)
            end
        end
        if life.studying then
            result = result or helpers.attempt(read, "research")
            if not result then return end
            surveyDue = result.survey == 1
            if not surveyDue then surveyDue = helpers.attempt(recordScore) end
            if result.restore == 1 then life.restoreGameplay = true end
        end
    end
    if current then return end
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then return end
    local host = View.find("W_Options_UE5_C")
    local kind, owner
    if host then
        kind = "options"
    elseif
        not life.studying
        and world:GetFullName():lower():find("mainmenu", 1, true)
        and (researchState() or {}).invite == 1
    then
        host, owner = mainMenu(world)
        kind = "invite"
    end
    if
        not host
        and surveyDue
        and life.studying
        and life.session
        and helpers.worldKey(world) == life.current
    then
        local options = View.find("W_MissionOptions_C")
        if options or View.find("W_MissionScore_ScorePanel_C") then
            host = options or View.find("W_MissionScore_C") or View.find("W_MissionEnd_C")
            kind = "survey"
        end
    end
    if not host then
        candidate = nil
        return
    end
    local key = kind .. host:GetAddress()
    if kind == "survey" then key = key .. "/" .. life.session end
    if candidate ~= key then
        candidate = key
        if kind ~= "options" then return end
        print("[Human Factor] Options / settings page found\n")
    end
    local view
    if kind == "invite" then
        view = Page.notice(host, owner)
    else
        view = (kind == "options" and Page or View).attach(host, kind)
    end
    if not view then return end
    current = view
    view.world, view.session = world, life.session
    if kind == "options" then
        view.confirmDraft = unsaved
        view:register()
    else
        draw(view)
        if current ~= view then return end
    end
    timer = assert(
        LoopInGameThreadWithDelay(100, function()
            if view ~= current or not helpers.active() or life.loading then return end
            check(pcall(update, view))
        end),
        "Menu timer unavailable"
    )
    if kind == "survey" then life.studying = nil end
end

local function tick()
    if not HFSettings then return end
    if not current then
        local now = os.time()
        if nextSearch and now < nextSearch then return end
        nextSearch = now + 1
    end
    check(pcall(search))
end

return { tick = tick, close = close }
