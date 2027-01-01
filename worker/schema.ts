import schema from "../data/research.json" with { type: "json" }
import game from "../data/gameplay.json" with { type: "json" }

export { schema }
export type ObjectData = Record<string, unknown>
export type Submission = ObjectData & {
    participant: string
    mission: string
    kind: "mission" | "survey"
}

const controls: Record<string, (string | number)[]> = { ...game.controls }
delete controls.doorPolicy
const legacyControls = { ...controls }
delete legacyControls.redTeam
delete legacyControls.blueTeam
legacyControls.mode = [0, 2, "SWAT"]

const integer = (value: unknown, max = 1_000_000): value is number =>
    typeof value === "number" && Number.isSafeInteger(value) && value >= 0 && value <= max

export function object(value: unknown): value is ObjectData {
    return !!value && typeof value === "object" && !Array.isArray(value)
}

export function exact(value: unknown, fields: string[]): value is ObjectData {
    return (
        object(value) &&
        Object.keys(value).length === fields.length &&
        fields.every(k => Object.hasOwn(value, k))
    )
}

export function identifier(value: unknown): value is string {
    return typeof value === "string" && /^[a-f0-9]{32}$/.test(value)
}

export const versionKeys = Object.keys(schema.version)

export function compatible(record: ObjectData, version?: typeof schema.version) {
    const versions = version ? [version] : [schema.version, ...schema.compatibleVersions]
    return versions.some(v => Object.entries(v).every(([key, value]) => record[key] === value))
}

export function consent(request: ObjectData, enroll: boolean) {
    const permissions = ["statistics", "surveys", "experiments"]
    const fields = [...versionKeys, "participant", "revision", "previous", "adult", ...permissions]
    if (!exact(request, fields) || !compatible(request) || !identifier(request.revision))
        return false
    if (enroll) {
        if (request.previous !== "") return false
    } else if (!identifier(request.previous) || request.previous === request.revision) {
        return false
    }
    if (request.adult !== true || !permissions.every(key => typeof request[key] === "boolean"))
        return false
    return request.statistics || request.surveys || (!enroll && !request.experiments)
}

function validMeasurements(mission: ObjectData) {
    if (mission.swatKilled !== null && !integer(mission.swatKilled, 512)) return false
    if (mission.durationMs === null) {
        if (mission.counts !== null || mission.intervals !== null || mission.calibration !== null)
            return false
        if (mission.deviation === "gap") return true
        return (
            mission.deviation === "shutdown" &&
            mission.swatKilled === null &&
            mission.outcome === "interrupted" &&
            mission.surveyDue === false
        )
    }
    const totals = mission.counts
    if (
        (mission.deviation !== "gap" && mission.deviation !== "none") ||
        !integer(mission.durationMs, 86_400_000) ||
        !exact(totals, schema.counts) ||
        !Object.values(totals).every(n => integer(n)) ||
        !exact(mission.intervals, schema.intervals) ||
        !Array.isArray(mission.calibration) ||
        mission.calibration.length !== 5
    )
        return false
    const counts = totals as Record<string, number>
    if (
        counts.verifiedOrders > counts.automaticOrders ||
        counts.evidence + counts.restraints > counts.verifiedOrders ||
        counts.visitedSites > counts.knownSites ||
        counts.rejectedMoves > counts.moves ||
        counts.recoveries > counts.stalls ||
        counts.restoredProgress > counts.recoveries ||
        counts.witnessed + counts.direct > counts.forecasts
    )
        return false
    for (const pair of Object.values(mission.intervals)) {
        if (
            !Array.isArray(pair) ||
            pair.length !== 2 ||
            !integer(pair[0]) ||
            (pair[0] === 0 ? pair[1] !== null : !integer(pair[1], pair[0] * 86_400_000))
        )
            return false
    }
    let resolved = 0
    for (const bin of mission.calibration) {
        if (
            !Array.isArray(bin) ||
            bin.length !== 4 ||
            !integer(bin[0]) ||
            !integer(bin[1], bin[0]) ||
            !integer(bin[2], bin[0] * 1e6) ||
            !integer(bin[3], bin[0] * 1e6)
        )
            return false
        resolved += bin[0]
    }
    return resolved === counts.direct + counts.witnessed
}

function validSurvey(survey: ObjectData) {
    if (
        survey.id !== "s-" + survey.mission ||
        typeof survey.linked !== "boolean" ||
        !exact(survey.answers, schema.questions)
    )
        return false
    let answered = false
    for (const [question, value] of Object.entries(survey.answers)) {
        if (value === null || (value === "na" && schema.questions.slice(0, 3).includes(question)))
            continue
        if (!integer(value, 5) || !value) return false
        answered = true
    }
    return answered
}

export function valid(
    record: ObjectData,
    kind: "mission" | "survey",
    version?: typeof schema.version,
): record is Submission {
    if (
        !exact(record, [...versionKeys, ...schema.common, ...schema[kind]]) ||
        !compatible(record, version) ||
        !identifier(record.revision) ||
        !identifier(record.participant) ||
        !identifier(record.mission) ||
        record.kind !== kind ||
        !integer(record.position)
    )
        return false
    const trial = record.position !== 0
    if (trial) {
        if (record.first !== "A" && record.first !== "B") return false
        const other = record.first === "A" ? "B" : "A"
        if (record.condition !== (record.position % 2 ? record.first : other)) return false
    } else if (record.first !== "" || record.condition !== "observational") return false
    if (kind === "survey") return validSurvey(record)
    const rules =
        record.schema === 1 && object(record.gameplay) && Object.hasOwn(record.gameplay, "mode")
            ? legacyControls
            : controls
    if (
        record.id !== record.mission ||
        record.build !== schema.build ||
        typeof record.map !== "string" ||
        !schema.missions.includes(record.map) ||
        typeof record.outcome !== "string" ||
        !schema.outcomes.includes(record.outcome) ||
        typeof record.surveyDue !== "boolean" ||
        (record.outcome === "interrupted" && record.surveyDue) ||
        !exact(record.gameplay, Object.keys(rules)) ||
        record.gameplay.enabled !== 1
    )
        return false
    for (const [key, value] of Object.entries(record.gameplay)) {
        const [normal, max] = rules[key]
        if (!integer(value, Number(max))) return false
        if (trial && value !== (key === "learning" ? Number(record.condition === "B") : normal))
            return false
    }
    return validMeasurements(record)
}

export function canonical(value: unknown): string {
    if (Array.isArray(value)) return "[" + value.map(canonical).join(",") + "]"
    if (!object(value)) return JSON.stringify(value)
    const fields = Object.keys(value)
        .sort()
        .map(key => JSON.stringify(key) + ":" + canonical(value[key]))
    return "{" + fields.join(",") + "}"
}

export async function digest(text: string) {
    const bytes = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text))
    return Array.from(new Uint8Array(bytes), b => b.toString(16).padStart(2, "0")).join("")
}
