import assert from "node:assert/strict"
import { timingSafeEqual } from "node:crypto"
import { test } from "node:test"

import { unstable_dev } from "wrangler"

import worker, { cleanup } from "./index.ts"
import { canonical, digest, schema, valid } from "./schema.ts"
import { migrate } from "./migrate.ts"
import { legacyKey } from "./storage.ts"
import game from "../data/gameplay.json" with { type: "json" }

crypto.subtle.timingSafeEqual ??= timingSafeEqual

class Bucket {
    entries = new Map()
    seq = 0
    async get(key) {
        return this.entries.get(key) ?? null
    }
    async head(key) {
        return this.get(key)
    }
    async put(key, data, options = {}) {
        const prev = this.entries.get(key)
        if (options.onlyIf instanceof Headers && prev) return null
        if (options.onlyIf?.etagMatches && options.onlyIf.etagMatches !== prev?.etag) return null
        const entry = {
            key,
            size: Buffer.byteLength(data),
            customMetadata: options.customMetadata,
            etag: String(++this.seq),
            uploaded: new Date(),
            json: async () => JSON.parse(data),
            text: async () => data,
        }
        this.entries.set(key, entry)
        if (this.interrupt && key.startsWith("records/")) await this.interrupt()
        return entry
    }
    async delete(keys) {
        for (const k of [keys].flat()) this.entries.delete(k)
    }
    async list({ prefix = "", limit = 1000 }) {
        const items = [...this.entries.values()].filter(e => e.key.startsWith(prefix))
        return { objects: items.slice(0, limit), truncated: items.length > limit }
    }
}

const participant = "a".repeat(32),
    revision = "b".repeat(32),
    mission = "c".repeat(32)
const enrollment = {
    ...schema.version,
    participant,
    revision,
    previous: "",
    adult: true,
    statistics: true,
    surveys: true,
    experiments: false,
}
const common = {
    ...schema.version,
    participant,
    revision,
    mission,
    condition: "observational",
    first: "",
    position: 0,
}
const gameRecord = {
    ...common,
    kind: "mission",
    id: mission,
    map: schema.missions[0],
    build: schema.build,
    outcome: "failed",
    surveyDue: true,
    deviation: "none",
    durationMs: 2380,
    swatKilled: null,
    gameplay: Object.fromEntries(Object.entries(game.controls).map(([k, x]) => [k, x[0]])),
    counts: Object.fromEntries(schema.counts.map(k => [k, 0])),
    intervals: Object.fromEntries(schema.intervals.map(k => [k, [0, null]])),
    calibration: Array.from({ length: 5 }, () => [0, 0, 0, 0]),
}
delete gameRecord.gameplay.doorPolicy
test("mission settings must match one complete gameplay schema", () => {
    const { redTeam, blueTeam, ...common } = gameRecord.gameplay
    const check = gameplay => valid({ ...gameRecord, gameplay }, "mission")
    assert.ok(!check({ ...gameRecord.gameplay, doorPolicy: 2 }))
    assert.ok(!check({ ...common, mode: 2 }))
    const earlier = { ...gameRecord, schema: 1, gameplay: { ...common, mode: 2 } }
    assert.ok(valid(earlier, "mission"))
    assert.ok(!valid({ ...earlier, gameplay: { ...common, mode: 3 } }, "mission"))
    assert.ok(check({ ...common, redTeam: 3, blueTeam: 2 }))
    assert.ok(!check({ ...common, mode: 0, redTeam }))
    assert.ok(!check({ ...common, blueTeam }))
    assert.ok(!check({ ...common, mode: 3 }))
    assert.ok(!check({ ...common, redTeam: 4, blueTeam }))
})

const survey = {
    ...common,
    id: "s-" + mission,
    kind: "survey",
    linked: true,
    answers: { suspect: 1, civilian: null, swat: "na", immersion: 3, overall: 5 },
}

function request(body, credential = "e", type = "application/json") {
    return {
        method: "POST",
        headers: { Authorization: "Bearer " + credential.repeat(64), "Content-Type": type },
        body: JSON.stringify(body),
    }
}

function fixture() {
    const env = {
        BUCKET: new Bucket(),
        COLLECT: "true",
        RETENTION_MONTHS: "12",
        LIMIT: { limit: async () => ({ success: true }) },
    }
    async function post(path, body, status, credential, type) {
        const url = "https://synthetic.invalid/v1/" + path
        const result = await worker.fetch(new Request(url, request(body, credential, type)), env)
        assert.equal(result.status, status, path)
        return result.json()
    }
    return { post, env }
}

test("private R2 round trip in a local Worker", async () => {
    const instance = await unstable_dev("index.ts", {
        local: true,
        persist: false,
        ip: "127.0.0.1",
        port: 0,
        logLevel: "error",
        vars: { COLLECT: "true", RETENTION_MONTHS: "12" },
        experimental: { disableExperimentalWarning: true, forceLocal: true, watch: false },
    })
    try {
        const check = await instance.fetch("/v1/protocol")
        assert.equal(check.status, 200)
        const post = async (path, body, expected = 200) => {
            const result = await instance.fetch("/v1/" + path, request(body, "9"))
            assert.equal(result.status, expected, path)
        }
        await post("enroll", enrollment)
        await post("mission", gameRecord)
        await post("mission", gameRecord)
        await post("mission", { ...gameRecord, durationMs: 4000 }, 409)
        await post("survey", survey)
        await post("receipt", { participant, mission, kind: "survey" })
        await post("delete", { participant })
        await post("mission", gameRecord, 410)
    } finally {
        await instance.stop()
    }
})

test("invalid request bytes are permanent failures but unreadable storage is retryable", async () => {
    const { env, post } = fixture()
    const url = "https://synthetic.invalid/v1/mission"
    for (const body of [null, "{", "[]", new Uint8Array([0xff])]) {
        const result = await worker.fetch(new Request(url, { ...request(gameRecord), body }), env)
        assert.equal(result.status, 400)
    }
    await env.BUCKET.put("access/" + participant + ".json", "{")
    await post("mission", gameRecord, 503)
    assert.equal(recordKeys(env.BUCKET).length, 0)
})

test("missing observations stay distinct from zero counts and crash recovery", async () => {
    const { post } = fixture()
    await post("enroll", enrollment, 200)
    const gap = {
        ...gameRecord,
        durationMs: null,
        counts: null,
        intervals: null,
        calibration: null,
    }
    await post("mission", gap, 400)
    await post("mission", { ...gap, deviation: "shutdown" }, 400)
    await post("mission", { ...gap, deviation: "gap" }, 200)
    await post("survey", survey, 200)
})

test("the study version excludes old queues while preserving removal rights", async () => {
    assert.equal(schema.version.protocol, 1)
    assert.equal(schema.version.consent, 1)
    assert.notEqual(schema.version.semblance, schema.archivedVersions[0].semblance)
    const { post, env } = fixture()
    const key = "access/" + participant + ".json"
    for (const version of schema.archivedVersions) {
        await post("enroll", { ...enrollment, ...version }, 400)
    }
    await post("enroll", { ...enrollment, adult: false }, 400)
    await post("enroll", { ...enrollment, statistics: false, surveys: false }, 400)
    await post("enroll", { ...enrollment, statistics: false, surveys: false, experiments: true }, 400)
    await post("enroll", enrollment, 200)
    const account = await (await env.BUCKET.get(key)).json()
    for (const version of schema.archivedVersions) {
        await post("mission", { ...gameRecord, ...version }, 400)
        await post("survey", { ...survey, ...version }, 400)
    }
    await post("mission", { ...gameRecord, revision: mission }, 403)
    account.consent = { ...enrollment, ...schema.archivedVersions[0] }
    await env.BUCKET.put(key, JSON.stringify(account))
    await post("mission", gameRecord, 403)
    await post("consent", { ...enrollment, previous: revision, revision: mission }, 409)
    assert.deepEqual([...env.BUCKET.entries.keys()], [key])
    env.COLLECT = "false"
    await post("mission", gameRecord, 503)
    await post("enroll", enrollment, 503)
    await post("withdraw", { participant }, 200)
    await post("delete", { participant }, 200)
    assert.ok(await env.BUCKET.head("withdrawals/" + participant + ".json"))
    assert.equal((await (await env.BUCKET.get(key)).json()).status, "deleted")
})

for (const mod of ["0.2.0", "0.2.1", "0.3.0"]) {
    test(`compatible consent and retries preserve ${mod} records with Semblance 0.9.1`, async () => {
        const { post, env } = fixture()
        const prior = { schema: 1, protocol: 1, consent: 1, mod, semblance: "0.9.1" }
        assert.deepEqual(schema.compatibleVersions.find(version => version.mod === mod), prior)
        const original = { ...enrollment, ...prior }
        await post("enroll", original, 200)
        await post("enroll", original, 200)
        await post("mission", { ...gameRecord, ...prior }, 200)
        await post("survey", survey, 409)
        await post("survey", { ...survey, ...prior }, 200)
        const saved = await env.BUCKET.get(recordKeys(env.BUCKET)[0])
        const { record } = await saved.json()
        assert.equal(record.mod, prior.mod)
        assert.equal(record.semblance, prior.semblance)
        const id = "d".repeat(32)
        await post("mission", { ...gameRecord, id, mission: id, mod: "9.9.9" }, 400)
        await post("mission", { ...gameRecord, id, mission: id }, 200)
        await post("consent", { ...enrollment, previous: revision, revision: id }, 200)
        await post("mission", { ...gameRecord, ...prior }, 403)
    })
}

test("same-version upgrades preserve consent and isolate earlier records", async () => {
    const { post } = fixture()
    const earlier = { ...schema.version, schema: 1 }
    assert.equal(schema.version.schema, 2)
    await post("enroll", { ...enrollment, ...earlier }, 200)
    await post("mission", { ...gameRecord, ...earlier }, 200)
    await post("survey", survey, 409)
    await post("survey", { ...survey, ...earlier }, 200)
    const id = "d".repeat(32)
    await post("mission", { ...gameRecord, id, mission: id }, 200)
})

test("an older survey cannot attach to a replacement build's mission", async () => {
    const { post } = fixture()
    await post("enroll", enrollment, 200)
    await post("mission", gameRecord, 200)
    await post("survey", { ...survey, semblance: "0.9.1" }, 400)
    await post("survey", { ...survey, schema: 1, semblance: "0.9.1" }, 409)
    await post("survey", { ...survey, schema: 1 }, 409)
    await post("survey", survey, 200)
})

test("stored consent must still authorize collection", async () => {
    const { post, env } = fixture()
    await post("enroll", enrollment, 200)
    const key = "access/" + participant + ".json"
    const account = await (await env.BUCKET.get(key)).json()
    for (const change of [{ adult: false }, { statistics: "false" }, { participant: mission }]) {
        account.consent = { ...enrollment, ...change }
        await env.BUCKET.put(key, JSON.stringify(account))
        await post("mission", gameRecord, 403)
    }
    assert.equal(recordKeys(env.BUCKET).length, 0)
})

test("leap-day retention uses the last day of the previous February", async () => {
    const { env } = fixture()
    const row = await env.BUCKET.put("records/example.json", "{}")
    row.uploaded = new Date("2023-02-28T12:00:00Z")
    const now = Date.UTC(2024, 1, 29, 12)
    await cleanup(env, now)
    assert.ok(await env.BUCKET.head(row.key))
    await cleanup(env, now + 1)
    assert.equal(await env.BUCKET.head(row.key), null)
})

test("duplicate submissions must match and expired receipts disappear", async () => {
    const { post, env } = fixture()
    await post("enroll", enrollment, 200)
    await post("enroll", enrollment, 200)
    await post("mission", gameRecord, 401, "d")
    await post("mission", gameRecord, 415, "e", "text/plain")
    await post("mission", { ...gameRecord, name: "ignored" }, 400)
    await post("mission", { ...gameRecord, protocol: 0 }, 400)
    await post("mission", { ...gameRecord, counts: { ...gameRecord.counts, evidence: -1 } }, 400)
    await post("mission", { ...gameRecord, name: "x".repeat(20000) }, 413)
    await post("survey", survey, 409)
    await post("mission", gameRecord, 200)
    await post("mission", gameRecord, 200)
    await post("mission", { ...gameRecord, durationMs: 2000 }, 409)
    await post("survey", survey, 200)
    await post("survey", { ...survey, answers: { ...survey.answers, overall: 6 } }, 400)
    await post("receipt", { participant, mission, kind: "survey" }, 200)
    await cleanup(env, Date.now() + 400 * 86_400_000)
    await post("receipt", { participant, mission, kind: "survey" }, 404)
})

test("survey consent does not authorize mission statistics or experiments", async () => {
    const { post, env } = fixture()
    await post("enroll", { ...enrollment, adult: false }, 400)
    await post("enroll", { ...enrollment, statistics: false }, 200)
    await post("mission", gameRecord, 403)
    await post("survey", { ...survey, linked: false }, 200)
    const next = "d".repeat(32)
    await post(
        "consent",
        { ...enrollment, previous: revision, revision: next, experiments: true },
        200,
    )
    await post("mission", gameRecord, 403)
    await post("mission", { ...gameRecord, revision: next }, 403)
    await post(
        "mission",
        { ...gameRecord, revision: next, position: 1, first: "A", condition: "A" },
        400,
    )
    env.COLLECT = "false"
    await post("enroll", enrollment, 503)
    await post("delete", { participant }, 401, "d")
    await post("delete", { participant }, 200)
    await post("delete", { participant }, 200)
    assert.equal((await env.BUCKET.list({ prefix: "records/" })).objects.length, 0)
})

test("withdrawal wins a race with a record and repeated enrollment", async () => {
    const { post, env } = fixture()
    await post("enroll", enrollment, 200)
    env.BUCKET.interrupt = () => post("withdraw", { participant }, 200)
    await post("mission", gameRecord, 409)
    await post("enroll", enrollment, 410)
    await post("mission", gameRecord, 410)
    assert.equal((await env.BUCKET.list({ prefix: "records/" })).objects.length, 0)
})

const recordKeys = bucket => [...bucket.entries.keys()].filter(k => k.startsWith("records/"))

test("interrupted observations survive retries and cannot receive a survey", async () => {
    const { post, env } = fixture()
    await post("enroll", enrollment, 200)
    const partial = {
        ...gameRecord,
        outcome: "interrupted",
        surveyDue: false,
        deviation: "gap",
        counts: { ...gameRecord.counts, moves: 2, rejectedMoves: 1 },
    }
    await post("mission", { ...partial, surveyDue: true }, 400)
    await post("mission", partial, 200)
    await post("mission", partial, 200)
    await post("survey", survey, 409)
    const keys = recordKeys(env.BUCKET)
    assert.equal(keys.length, 1)
    const stored = await env.BUCKET.get(keys[0])
    assert.deepEqual((await stored.json()).record, partial)
})
async function legacyMission(bucket, record = gameRecord) {
    const old = legacyKey(participant, mission, "mission")
    const doc = {
        record,
        ingested: Date.UTC(2026, 11, 30, 18, 56, 6),
        sha256: await digest(canonical(record)),
    }
    const row = await bucket.put(old, JSON.stringify(doc))
    row.uploaded = new Date(doc.ingested + 25)
    return row
}

test("flat keys pair a late survey with its original mission, including retries", async () => {
    const { post, env } = fixture()
    await post("enroll", enrollment, 200)
    await post("mission", gameRecord, 200)
    await post("survey", survey, 200)
    await post("survey", survey, 200)
    await post("mission", gameRecord, 200)
    const [game, feedback] = recordKeys(env.BUCKET)
    const pattern = /^records\/\d{4}-\d\d-\d\d_\d\d-\d\d-\d\dZ_[a-z_]+_[a-f0-9]{20}_mission\.json$/
    assert.match(game, pattern)
    assert.equal(feedback, game.replace("_mission.json", "_survey.json"))
    assert.equal(recordKeys(env.BUCKET).length, 2)
    assert.equal(game.includes(participant), false)
    await post("delete", { participant }, 200)
    assert.deepEqual(recordKeys(env.BUCKET), [])
    assert.equal((await env.BUCKET.list({ prefix: "index/" })).objects.length, 0)
})

test("survey-only filenames disclose no map", async () => {
    const { post, env } = fixture()
    await post("enroll", { ...enrollment, statistics: false }, 200)
    await post("survey", { ...survey, linked: false }, 200)
    assert.match(recordKeys(env.BUCKET)[0], /Z_survey-only_[a-f0-9]{20}_survey\.json$/)
})

test("verified move retains the receipt, retry behavior and survey association", async () => {
    const { post, env: { BUCKET: bucket } } = fixture()
    await post("enroll", enrollment, 200)
    const original = await legacyMission(bucket)
    const receipt = { participant, mission, kind: "mission" }
    await post("mission", gameRecord, 200)
    assert.equal(recordKeys(bucket).length, 1)
    await assert.rejects(migrate(bucket, true))
    assert.deepEqual(await migrate(bucket), { verified: 1, retired: 0 })
    const copy = recordKeys(bucket).find(k => k !== original.key)
    assert.match(copy, /^records\/2026-12-30_18-56-06Z_/)
    assert.equal(await (await bucket.get(copy)).text(), await original.text())
    await post("survey", survey, 200)
    assert.deepEqual(await migrate(bucket, true), { verified: 1, retired: 1 })
    assert.equal((await post("receipt", receipt, 200)).received, original.uploaded.getTime())
    assert.equal(await bucket.get(original.key), null)
    assert.deepEqual(recordKeys(bucket), [copy, copy.replace("_mission.json", "_survey.json")])
    await post("mission", gameRecord, 200)
    await post("survey", survey, 200)
    await post("delete", { participant }, 200)
    assert.deepEqual(recordKeys(bucket), [])
})

test("archived Semblance records can migrate but cannot receive new surveys", async () => {
    const { post, env: { BUCKET: bucket } } = fixture()
    await post("enroll", enrollment, 200)
    const archived = { ...gameRecord, ...schema.archivedVersions.at(-1) }
    await post("mission", archived, 400)
    const original = await legacyMission(bucket, archived)
    assert.deepEqual(await migrate(bucket), { verified: 1, retired: 0 })
    const copy = recordKeys(bucket).find(k => k !== original.key)
    assert.equal(await (await bucket.get(copy)).text(), await original.text())
    await post("survey", survey, 409)
})

test("damaged destinations leave the original untouched", async () => {
    const { post, env: { BUCKET: bucket } } = fixture()
    await post("enroll", enrollment, 200)
    const original = await legacyMission(bucket)
    await migrate(bucket)
    const copy = recordKeys(bucket).find(k => k !== original.key)
    await bucket.put(copy, "{}")
    await assert.rejects(migrate(bucket, true))
    assert.equal(await bucket.get(original.key), original)
})

test("deletion is scoped to the owner and resumes after a full batch", async () => {
    const { post, env: { BUCKET: bucket } } = fixture()
    await post("enroll", enrollment, 200)
    const another = "d".repeat(32)
    await post("enroll", { ...enrollment, participant: another }, 200)
    await post("mission", { ...gameRecord, participant: another }, 200)
    const [otherKey] = recordKeys(bucket)
    for (let i = 1; i <= 25; ++i) {
        const id = i.toString(16).padStart(32, "0")
        await post("mission", { ...gameRecord, id, mission: id }, 200)
    }
    await post("delete", { participant }, 503)
    await post("delete", { participant }, 200)
    assert.deepEqual(recordKeys(bucket), [otherKey])
})
