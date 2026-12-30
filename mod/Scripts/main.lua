local modules = {
    "core/session",
    "npc/tuning",
    "swat/access",
    "swat/crew",
    "swat/tasks",
    "swat/assistance",
    "core/helpers",
    "core/telemetry",
    "ui/notifications",
    "npc/eligibility",
    "npc/expressions",
    "npc/recovery",
    "npc/perception",
    "npc/archetypes",
    "ui/morale",
    "npc/observation",
    "swat/doors",
    "swat/approach",
    "swat/navigation",
    "swat/spacing",
    "npc/restoration",
    "npc/interventions",
    "npc/movement",
    "swat/coordination",
    "npc/sampling",
    "core/lifecycle",
    "swat/commands",
    "core/bridge",
    "ui/cinematic",
    "ui/technical",
    "ui/inspector",
    "ui/controls",
    "menu/content",
    "menu/widgets",
    "menu/page",
    "menu/options",
    "core/polling",
}

-- UE4SS caches modules across reloads
if package and package.loaded then
    for _, name in ipairs(modules) do
        package.loaded[name] = nil
    end
end
for _, name in ipairs(modules) do
    require(name)
end
