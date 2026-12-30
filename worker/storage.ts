import { digest, identifier, schema } from "./schema.ts"

export const create = { onlyIf: new Headers({ "If-None-Match": "*" }) }

export interface Anchor {
    at: number
    map: string
}

export function indexKey(id: string, mission: string) {
    return `index/${id}-${mission}.json`
}

export function legacyKey(id: string, mission: string, kind: string) {
    return `records/${id}/${mission}/${kind}.json`
}

// Retries and linked surveys must reuse the mission's original timestamp
export async function reserve(bucket: R2Bucket, id: string, mission: string, anchor: Anchor) {
    const key = indexKey(id, mission)
    if (await bucket.put(key, JSON.stringify(anchor), create)) return anchor
    const existing = await bucket.get(key)
    if (!existing) throw new Error("Missing record index")
    return existing.json<Anchor>()
}

export async function stem(id: string, mission: string, anchor: Anchor) {
    if (
        !identifier(id) || !identifier(mission) || !Number.isSafeInteger(anchor.at) ||
        !(schema.missions.includes(anchor.map) || anchor.map === "survey-only")
    )
        throw new Error("Invalid record index")
    const utc = new Date(anchor.at).toISOString().slice(0, 19)
    const time = utc.replace("T", "_").replaceAll(":", "-")
    const code = (await digest(id + "/" + mission)).slice(0, 20)
    return `records/${time}Z_${anchor.map}_${code}`
}

export async function lookup(bucket: R2Bucket, id: string, mission: string) {
    const row = await bucket.get(indexKey(id, mission))
    return row ? await stem(id, mission, await row.json<Anchor>()) : null
}

export async function findRecord(
    bucket: R2Bucket, id: string, mission: string, kind: string, base: string | null,
) {
    const current = base && await bucket.get(base + "_" + kind + ".json")
    return current || await bucket.get(legacyKey(id, mission, kind))
}

export function received(item: R2Object) {
    return Number(item.customMetadata?.received ?? item.uploaded.getTime())
}

async function indexedKeys(bucket: R2Bucket, key: string) {
    const match = /^index\/([a-f0-9]{32})-([a-f0-9]{32})\.json$/.exec(key)
    if (!match) throw new Error("Invalid index key")
    const base = await lookup(bucket, match[1], match[2])
    return base ? [base + "_mission.json", base + "_survey.json"] : []
}

export async function unusedIndex(bucket: R2Bucket, key: string) {
    for (const record of await indexedKeys(bucket, key)) {
        if (await bucket.head(record)) return false
    }
    return true
}

export async function deleteRecords(bucket: R2Bucket, id: string) {
    const legacy = await bucket.list({ prefix: "records/" + id + "/", limit: 256 })
    if (legacy.objects.length) await bucket.delete(legacy.objects.map(o => o.key))
    const page = await bucket.list({ prefix: "index/" + id + "-", limit: 24 })
    const keys = page.objects.map(o => o.key)
    const records = (await Promise.all(keys.map(key => indexedKeys(bucket, key)))).flat()
    // Keep the lookup until both objects are gone so interrupted deletion can resume
    if (records.length) await bucket.delete(records)
    if (keys.length) await bucket.delete(keys)
    return !legacy.truncated && !page.truncated
}
