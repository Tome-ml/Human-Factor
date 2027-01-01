local Crew = require("swat/crew")
local responsibilities = {
    "Stay with you and help with nearby tasks.",
    "Handle mission tasks and scout ahead when exploration is on.",
    "Scout or handle tasks when another team can stay with you. Otherwise, help nearby.",
    "Wait for your orders. Officers still respond to threats.",
}
local levels = { "Very low", "Low", "Normal", "High", "Very high" }
local presets = { "Recommended", "Realistic", "Unpredictable", "Aggressive", "Custom" }
local pages = {
    General = {
        {
            "enabled",
            "Enable Human Factor",
            false,
            "Apply to stop runtime changes on the next update. Turn on for the next mission."
                .. " The PAK still changes difficulty and AI behavior, including perception,"
                .. " aim and action choices. Close the game and remove the PAK to undo those.",
        },
        {
            "preset",
            "Behavioral preset",
            presets,
            {
                "Balance individual reactions with the mission and difficulty you selected.",
                "Suspects act more cautiously under pressure. Civilians panic more easily.",
                "Widen individual differences. Civilians react more strongly to nearby distress.",
                "Suspects react sooner and resist pressure to surrender.",
                "Use your last individual character settings.",
            },
        },
        {
            "learning",
            "Adaptive learning",
            false,
            "Characters learn from earlier outcomes. Officers can learn which orders you prefer.",
        },
        {
            "memory",
            "Psychological memory",
            false,
            "Characters remember past experiences and familiar places when making decisions.",
        },
        {
            "social",
            "Social influence",
            false,
            "Characters react to distress and other behavior they see nearby.",
        },
        {
            "variation",
            "Behavioral variability",
            levels,
            "Higher values make differences between characters more pronounced.",
        },
    },
    Suspects = {
        {
            "aggression",
            "Aggression",
            levels,
            "More aggressive suspects turn faster in combat and resist pressure to give up.",
        },
        {
            "preservation",
            "Self-preservation",
            levels,
            "Cautious suspects take fewer risks when they lose control.",
        },
        {
            "stress",
            "Stress sensitivity",
            levels,
            "How strongly danger affects a suspect's emotional state.",
        },
        {
            "surrender",
            "Surrender willingness",
            levels,
            "How readily a suspect gives in when challenged.",
        },
        {
            "reaction",
            "Reaction time",
            { "Very short", "Short", "Normal", "Long", "Very long" },
            "Longer reaction times delay a suspect's aim in combat.",
        },
        {
            "hesitation",
            "Decision hesitation",
            levels,
            "How long suspects hesitate before responding.",
        },
        {
            "morale",
            "Morale",
            levels,
            "Higher morale helps suspects resist pressure and regain composure sooner.",
        },
    },
    Civilians = {
        {
            "compliance",
            "Compliance",
            levels,
            "How readily civilians follow your instructions.",
        },
        { "panic", "Panic sensitivity", levels, "How easily danger unsettles civilians." },
        {
            "flight",
            "Flight tendency",
            levels,
            "Civilians withdraw more and cower for less time. The game decides when they run.",
        },
        {
            "influence",
            "Social influence",
            levels,
            "How strongly civilians react to what others do.",
        },
        {
            "recovery",
            "Stress recovery",
            levels,
            "How quickly civilians calm down after danger passes.",
        },
    },
    SWAT = {
        { "redTeam", "Red Team", Crew.roles, responsibilities },
        { "blueTeam", "Blue Team", Crew.roles, responsibilities },
        { "explore", "Independent exploration", false, "Let idle officers scout ahead." },
        {
            "doorPolicy",
            "Door interactions",
            { "Restricted", "Mechanical", "Unrestricted" },
            {
                "Officers can open unlocked doors and clear accessible rooms.",
                "Officers can also kick locked doors or use an available ram.",
                "Also allow C2 on eligible locked doors when the team has it.",
            },
        },
        {
            "restrain",
            "Automatic restraints",
            false,
            "Let officers restrain people without an order.",
        },
        {
            "collect",
            "Automatic evidence collection",
            false,
            "Let officers secure nearby evidence.",
        },
        {
            "navigation",
            "Navigation recovery",
            false,
            "Let officers try to move again when they get stuck.",
        },
        {
            "spacing",
            "Formation spacing",
            levels,
            "Higher values make trailing officers slow down more outside combat.",
        },
        {
            "initiative",
            "Initiative",
            levels,
            "At higher values, idle officers look for work sooner.",
        },
    },
}

local function reason(values, key)
    if key ~= "enabled" and values.enabled == 0 then return "Enable Human Factor first." end
    if key == "influence" and values.social == 0 then
        return "Turn on Social influence in General."
    end
    if key == "doorPolicy" and values.explore ~= 1 then
        return "Enable Independent exploration first."
    end
    if
        (key == "explore" or key == "doorPolicy")
        and not Crew.canSearch(values, 1)
        and not Crew.canSearch(values, 2)
    then
        return "Set a team to Search or Flexible first."
    end
    if
        (key == "collect" or key == "restrain" or key == "initiative")
        and not Crew.permits(values, 1)
        and not Crew.permits(values, 2)
    then
        return "Both teams are waiting for your orders."
    end
end

local invitation = [[<EmphasisYellow>HUMAN FACTOR</>
Help improve AI behavior

Tome.ml studies how machine learning affects the realism of characters in Ready or Not. Joining is optional. You can change your choices at any time in Options > Human Factor > Research.]]

local information =
    [[Tome.ml studies whether characters feel more realistic when they learn from earlier outcomes. You must be at least 18 to join. All gameplay features work offline. You can decline or leave at any time.

Choose statistics or surveys, or both. Experiments require at least one of these permissions. Accept All includes experiments and mission statistics, with a survey every fifth eligible mission. We verify your enrollment before participation starts on an eligible mission. Changing permissions stops collection and clears unsent records.

Mission statistics include the map, time played, outcome and settings. We count observed character responses, officer tasks and movement. We also record reported SWAT deaths. We measure how often the model's predictions match later events. We save progress about every five seconds and share interrupted attempts too.

You can skip a survey or any question. Choose every eligible mission, every fifth eligible mission or Never. Surveys include your ratings and show which questions you skipped. Each survey includes random participant and mission IDs, a survey ID, your consent revision and software and study versions. Surveys alone contain no gameplay statistics. If you share both, we link them by mission.

Controlled experiments are a separate choice. Selected missions use standard settings. We randomly choose whether learning starts on or off, then switch it each mission. We record the condition and order even with survey-only participation. Your saved settings stay intact. Turn off experiments to return to your own settings.

Tome.ml researchers may compare results and publish group findings. There is no reward or penalty for participating.]]

local privacy =
    [[Records are pseudonymous. A random ID links your contributions. We exclude names, account IDs, chat, audio, images, hardware details, save files and replays. We do not ask for your date of birth.

Windows protects a private key and up to 24 pending records in your local HumanFactor Research folder. Pending records expire after 30 days or 12 failed uploads. We send them by HTTPS to research.tome.ml. Cloudflare processes your IP address to deliver requests. The study keeps no IP log.

Only authorized researchers can access the private Cloudflare R2 bucket and downloaded copies. We keep submissions for up to 12 months. Consent verification and withdrawal records may remain for up to 12 months after you leave.

In Options > Human Factor > Research, withdraw to stop collection and cancel pending uploads. Earlier submissions stay until they expire. Request deletion there for earlier removal. This includes the development study if its encrypted key is still present. Wait for confirmation before removing local data. Lost keys cannot be recovered.

Offline copies and backups may take longer to update. Published group findings cannot be withdrawn. A request already in transit may arrive before withdrawal.]]

local realism = {
    "Choose a rating",
    "Very unrealistic",
    "Unrealistic",
    "Neither realistic nor unrealistic",
    "Realistic",
    "Very realistic",
    "Not Applicable",
}
local questions = {
    { "How realistically did the suspects behave?", realism },
    { "How realistically did the civilians behave?", realism },
    {
        "How competent were your SWAT teammates?",
        {
            "Choose a rating",
            "Very incompetent",
            "Incompetent",
            "Neither competent nor incompetent",
            "Competent",
            "Very competent",
            "Not Applicable",
        },
    },
    {
        "How immersive was the mission?",
        {
            "Choose a rating",
            "Not at all immersive",
            "Slightly immersive",
            "Moderately immersive",
            "Very immersive",
            "Extremely immersive",
        },
    },
    { "How realistic did the AI feel overall?", { table.unpack(realism, 1, #realism - 1) } },
}

return {
    pages = pages,
    reason = reason,
    invitation = invitation,
    notice = {
        { page = "information", title = "Notice", text = information },
        { page = "privacy", title = "Privacy", text = privacy },
    },
    questions = questions,
}
