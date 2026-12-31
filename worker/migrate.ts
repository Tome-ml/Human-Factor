import { canonical, digest, exact, object, schema, valid } from "./schema.ts"
import { create, indexKey, legacyKey, lookup, received, reserve, stem } from "./storage.ts"

const legacy = /^records\/([a-f0-9]{32})\/([a-f0-9]{32})\/(mission|survey)\.json$/

function check(ok: unknown): asserts ok {
    if (!ok) throw new Error("Record migration check failed")
}

async function source(bucket: R2Bucket, key: string) {
    const match = legacy.exec(key)
    check(match)
    const [, id, mission, kind] = match
    const row = await bucket.get(key)
    check(row && row.size < 32768)
    const text = await row.text()
    const doc: unknown = JSON.parse(text)
    check(exact(doc, ["record", "ingested", "sha256"]))
    const record = doc.record
    check(object(record) && (kind === "mission" || kind === "survey"))
    check(valid(record, kind) || schema.archivedVersions.some(v => valid(record, kind, v)))
    check(record.participant === id && record.mission === mission)
    check(typeof doc.ingested === "number" && Number.isSafeInteger(doc.ingested))
    check(doc.sha256 === await digest(canonical(record)))
    return { id, mission, kind, row, text, record, at: doc.ingested }
}

async function move(bucket: R2Bucket, key: string, finish: boolean) {
    const item = await source(bucket, key)
    const { id, mission, kind, row, text } = item
    const access = "access/" + id + ".json"
    const owner = await bucket.head(access)
    check(owner && !(await bucket.head("withdrawals/" + id + ".json")))
    let base = await lookup(bucket, id, mission)
    if (!base) {
        check(!finish)
        const first = item.record.linked
            ? await source(bucket, legacyKey(id, mission, "mission"))
            : item
        const anchor = { at: first.at, map: String(first.record.map ?? "survey-only") }
        base = await stem(id, mission, await reserve(bucket, id, mission, anchor))
    }
    if (kind === "mission" || !item.record.linked) {
        const map = String(item.record.map ?? "survey-only")
        check(base === await stem(id, mission, { at: item.at, map }))
    }
    const dest = base + "_" + kind + ".json"
    const inserted = !finish && await bucket.put(dest, text, {
        ...create,
        httpMetadata: { contentType: "application/json" },
        customMetadata: { received: String(received(row)) },
    })
    const copy = await bucket.get(dest)
    const current = await bucket.head(key)
    const account = await bucket.head(access)
    if (!account || account.etag !== owner.etag || !current || current.etag !== row.etag) {
        if (inserted) await bucket.delete(dest)
        throw new Error("Source or participation changed during migration")
    }
    check(copy && copy.size === row.size && received(copy) === received(row))
    check(await copy.text() === text)
    check(await lookup(bucket, id, mission) === base)
    if (finish) {
        check((await bucket.head(key))?.etag === row.etag)
        check((await bucket.head(dest))?.etag === copy.etag)
        await bucket.delete(key)
        check(!(await bucket.head(key)))
        check(await bucket.head(indexKey(id, mission)))
    }
}

// Operators verify the copies in a separate pass before retiring legacy keys
export async function migrate(bucket: R2Bucket, finish = false) {
    let cursor: string | undefined
    let verified = 0
    do {
        const page = await bucket.list({ prefix: "records/", cursor })
        for (const item of page.objects) {
            if (!legacy.test(item.key)) continue
            await move(bucket, item.key, finish)
            ++verified
        }
        cursor = page.truncated ? page.cursor : undefined
    } while (cursor)
    return { verified, retired: finish ? verified : 0 }
}
