import {
    canonical,
    compatible,
    consent,
    digest,
    exact,
    identifier,
    object,
    type ObjectData,
    type Submission,
    schema,
    valid,
    versionKeys,
} from "./schema.ts"
import {
    create,
    deleteRecords,
    findRecord,
    indexKey,
    legacyKey,
    lookup,
    received,
    reserve,
    stem,
    unusedIndex,
} from "./storage.ts"

interface Env {
    BUCKET: R2Bucket
    LIMIT: RateLimit
    RETENTION_MONTHS: string
    COLLECT: string
}

interface Account {
    verifier: string
    status: "active" | "withdrawn" | "deleted"
    consent?: ObjectData
    at: number
}

const maxBytes = 16_384
const routePattern = /^\/v1\/(protocol|enroll|consent|mission|survey|receipt|withdraw|delete)$/
const respond = (status: number, data: ObjectData = {}) =>
    Response.json(
        { ok: status === 200, ...data },
        {
            status,
            headers: { "Cache-Control": "no-store" },
        },
    )

function same(a: string, b: string) {
    const encode = new TextEncoder()
    return crypto.subtle.timingSafeEqual(encode.encode(a), encode.encode(b))
}

async function read(request: Request) {
    const reader = request.body?.getReader()
    if (!reader) return respond(400)
    const buffer = new Uint8Array(maxBytes)
    let size = 0
    for (;;) {
        const { done, value } = await reader.read()
        if (done) break
        if (value.length > buffer.length - size) {
            await reader.cancel()
            return respond(413)
        }
        buffer.set(value, size)
        size += value.length
    }
    const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false })
    try {
        const body: unknown = JSON.parse(decoder.decode(buffer.subarray(0, size)))
        return object(body) ? body : respond(400)
    } catch {
        return respond(400)
    }
}

async function account(bucket: R2Bucket, key: string) {
    const row = await bucket.get(key)
    return row && { value: await row.json<Account>(), etag: row.etag }
}

function accountKey(id: string) {
    return `access/${id}.json`
}

async function handle(request: Request, env: Env) {
    const url = new URL(request.url)
    const route = routePattern.exec(url.pathname)?.[1]
    if (url.search || !route) return respond(404)
    const { BUCKET: bucket } = env
    const months = Number(env.RETENTION_MONTHS)
    const open = env.COLLECT === "true" && months === schema.months
    if (!open && !["delete", "withdraw", "receipt"].includes(route)) return respond(503)
    const source = request.headers.get("CF-Connecting-IP") || "local"
    const limit = await env.LIMIT.limit({ key: await digest("network/" + source) })
    if (!limit.success) return respond(429)
    if (route === "protocol") {
        if (request.method !== "GET") return respond(405)
        return respond(200, { version: schema.version, months })
    }
    if (request.method !== "POST") return respond(405)
    if (
        request.headers.get("Content-Type")?.split(";")[0].trim() !== "application/json" ||
        request.headers.has("Content-Encoding")
    )
        return respond(415)
    if (Number(request.headers.get("Content-Length")) > maxBytes) return respond(413)
    const auth = request.headers.get("Authorization")
    if (!auth || !/^Bearer [a-f0-9]{64}$/.test(auth)) return respond(401)
    const body = await read(request)
    if (body instanceof Response) return body
    const id = body.participant
    if (!identifier(id)) return respond(400)
    const key = accountKey(id)
    const verifier = await digest("human-factor/v1/" + id + "/" + auth.slice(7))
    const old = await account(bucket, key)
    if (old && !same(old.value.verifier, verifier)) return respond(401)

    const at = Date.now()
    const conditional = old ? { onlyIf: { etagMatches: old.etag } } : create
    if (route === "withdraw" || route === "delete") {
        if (!exact(body, ["participant"])) return respond(400)
        const deleted = route === "delete" || old?.value.status === "deleted"
        const status = deleted ? "deleted" : "withdrawn"
        if (
            old?.value.status !== status &&
            !(await bucket.put(key, JSON.stringify({ verifier, status, at }), conditional))
        )
            return respond(503)
        await bucket.put("withdrawals/" + id + ".json", JSON.stringify({ at }), create)
        if (deleted && !(await deleteRecords(bucket, id))) return respond(503)
        return respond(200)
    }
    if (old && old.value.status !== "active") return respond(410)
    const scope = old?.value.consent
    if (route === "enroll" || route === "consent") {
        const enroll = route === "enroll"
        if (!consent(body, enroll)) return respond(400)
        if (old && canonical(scope) === canonical(body)) return respond(200)
        if (enroll && old) return respond(409)
        if (!enroll && (!scope || !compatible(scope) || body.previous !== scope.revision))
            return respond(409)
        const value = { verifier, status: "active", consent: body, at }
        return respond((await bucket.put(key, JSON.stringify(value), conditional)) ? 200 : 409)
    }

    if (!old || !scope) return respond(401)
    if (route === "receipt") {
        if (
            !exact(body, ["participant", "mission", "kind"]) ||
            !identifier(body.mission) ||
            (body.kind !== "mission" && body.kind !== "survey")
        )
            return respond(400)
        const base = await lookup(bucket, id, body.mission)
        const row = (base && await bucket.head(base + "_" + body.kind + ".json")) ||
            await bucket.head(legacyKey(id, body.mission, body.kind))
        return respond(row ? 200 : 404, row ? { received: received(row) } : {})
    }
    if (route !== "survey" && route !== "mission") return respond(404)
    if (!valid(body, route)) return respond(400)
    const allowed = route === "mission" ? scope.statistics : scope.surveys
    if (
        scope.participant !== id ||
        !consent(scope, scope.previous === "") ||
        scope.revision !== body.revision ||
        !allowed ||
        scope.experiments !== (body.condition !== "observational") ||
        (body.surveyDue && !scope.surveys)
    )
        return respond(403)
    return storeRecord(bucket, body, at, old.etag)
}

async function storeRecord(bucket: R2Bucket, body: Submission, at: number, etag: string) {
    const { participant: id, mission, kind: route } = body
    const base = await lookup(bucket, id, mission)
    const hash = await digest(canonical(body))
    const prior = await findRecord(bucket, id, mission, route, base)
    if (prior) {
        const existing = await prior.json<{ sha256: string }>()
        return existing.sha256 === hash ? respond(200, { id: body.id }) : respond(409)
    }

    let anchor = { at, map: route === "mission" ? String(body.map) : "survey-only" }
    if (route === "survey") {
        const linked = await findRecord(bucket, id, mission, "mission", base)
        if (!!body.linked !== !!linked) return respond(409)
        if (linked) {
            const { record, ingested } = await linked.json<{
                record: ObjectData
                ingested: number
            }>()
            if (
                versionKeys.some(key => record[key] !== body[key]) ||
                record.participant !== id || record.mission !== mission || !record.surveyDue ||
                ["condition", "first", "position", "revision"].some(k => body[k] !== record[k])
            )
                return respond(409)
            anchor = { at: ingested, map: String(record.map) }
        }
    } else if (await findRecord(bucket, id, mission, "survey", base)) {
        return respond(409)
    }

    const location = await reserve(bucket, id, mission, anchor)
    if (location.map !== anchor.map) return respond(409)
    const record = (await stem(id, mission, location)) + "_" + route + ".json"
    const data = JSON.stringify({ record: body, ingested: at, sha256: hash })
    const inserted = await bucket.put(record, data, create)
    if (!inserted) {
        const other = await bucket.get(record)
        if (!other || (await other.json<{ sha256: string }>()).sha256 !== hash) return respond(409)
    }

    // Consent can change while R2 writes the record
    const access = accountKey(id)
    const after = await bucket.head(access)
    if (after?.etag !== etag) {
        if (inserted) await bucket.delete(record)
        const key = indexKey(id, mission)
        const state = await account(bucket, access)
        if (state?.value.status !== "active" && await unusedIndex(bucket, key))
            await bucket.delete(key)
        return respond(409)
    }
    return respond(200, { id: body.id })
}

export async function cleanup(env: Env, now: number) {
    const bucket = env.BUCKET
    const months = Number(env.RETENTION_MONTHS)
    if (!Number.isInteger(months) || months < 1 || months > 120) throw new Error("retention")
    const cutoff = new Date(now)
    const day = cutoff.getUTCDate()
    cutoff.setUTCMonth(cutoff.getUTCMonth() - months)
    if (cutoff.getUTCDate() !== day) cutoff.setUTCDate(0)
    const checkpoint = "maintenance/cursor"
    const previous = await bucket.get(checkpoint)
    const cursor = await previous?.text()
    const options = { limit: 128, cursor: cursor || undefined, include: ["customMetadata"] }
    const page = await bucket.list(options)
    const expired = []
    for (const item of page.objects) {
        if (item.key.startsWith("access/")) {
            const state = await account(bucket, item.key)
            if (!state || state.value.status === "active") continue
            const id = item.key.slice(7, -5)
            await bucket.put(
                "withdrawals/" + id + ".json",
                JSON.stringify({ at: state.value.at }),
                create,
            )
            if (state.value.status === "deleted" && !(await deleteRecords(bucket, id))) continue
            if (state.value.at < cutoff.getTime()) expired.push(item.key)
            continue
        }
        if (item.key.startsWith("index/") && item.uploaded < cutoff) {
            if (await unusedIndex(bucket, item.key)) expired.push(item.key)
        } else if (item.key.startsWith("records/") && received(item) < cutoff.getTime()) {
            expired.push(item.key)
        } else if (item.key.startsWith("withdrawals/") && item.uploaded < cutoff) {
            const access = item.key.replace("withdrawals/", "access/")
            if (!(await bucket.head(access))) expired.push(item.key)
        }
    }
    if (expired.length) await bucket.delete(expired)
    await bucket.put(checkpoint, page.truncated ? page.cursor : "")
}

export default {
    async fetch(request: Request, env: Env): Promise<Response> {
        try {
            return await handle(request, env)
        } catch {
            return respond(503)
        }
    },
    async scheduled(event: ScheduledController, env: Env) {
        await cleanup(env, event.scheduledTime)
    },
}
