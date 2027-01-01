from collections import Counter
from itertools import chain
from statistics import median

from human_factor.reference import observations

from .report import finite


class Administration:
    def __init__(self):
        self.counts = Counter()
        self.jobs, self.orders, self.incomplete = {}, {}, {}
        self.targets, self.starts, self.owners, self.evidence = {}, {}, {}, {}
        self.dispatched, self.acknowledged, self.verified = set(), set(), set()
        self.resolved, self.interrupted, self.reassigned = set(), set(), set()
        self.retries, self.unverified_orders, self.recoveries = set(), set(), set()

    def observe(self, row, metrics):
        event, current, index, now = (
            row["event"],
            row["session"],
            row["seq"],
            row.get("gameSeconds"),
        )
        self.counts[event] += 1
        order = current, row.get("orderSeq")
        task = current, row.get("targetId")
        if event == "adminDiscovered":
            self.jobs[current, index] = "pending"
        elif event == "adminObservedComplete" and task in self.jobs:
            self.resolved.add(task)
        elif event == "adminTask":
            if task not in self.jobs or (
                row.get("state") == "completed" and task not in self.resolved
            ):
                metrics.errors["unlinked task transition"] += 1
            else:
                self.jobs[task] = row.get("state")
        elif event == "adminEnd" and row.get("reason") in ("player command", "player cancelled"):
            self.counts["player overrides"] += 1
        if event in ("adminInterrupted", "adminReassigned") and task in self.jobs:
            if (
                order not in self.orders
                or order not in self.dispatched
                or self.targets[order] != task[1]
            ):
                metrics.errors["unlinked administrative transfer"] += 1
            elif event == "adminInterrupted":
                self.interrupted.add(task)
            else:
                self.reassigned.add(task)
        if event in ("adminUnverified", "adminDispatchFailed") and order in self.orders:
            self.unverified_orders.add(order)
        if event == "adminOwner" and order in self.orders:
            if (
                order not in self.dispatched
                or row.get("targetId") != self.targets[order]
                and "targetId" in row
                or type(row.get("officer")) is not int
            ):
                metrics.errors["unlinked administrative owner"] += 1
                return False
            selected = row.get("selectedTeam") is True
            if selected:
                self.acknowledged.add(order)
            else:
                self.counts["external owners"] += 1
            self.owners[order] = row["officer"] if selected and order not in self.owners else None
        if (
            event in ("adminOwner", "adminInterrupted", "adminVerified")
            and order in self.dispatched
            and order in self.orders
        ):
            officer = row.get("observedOwner" if event == "adminVerified" else "officer")
            if (
                type(officer) is int
                and self.owners.get(order) == officer
                and self.targets[order] == task[1]
                and self.orders[order] == row.get("kind")
                and (event == "adminVerified" or row.get("selectedTeam") is True)
                and row.get("intervened") is not True
                and (
                    event != "adminInterrupted"
                    or row.get("reason") == "activity released"
                    and row.get("engaged") is True
                )
            ):
                self.evidence[current, index] = (
                    event,
                    order[1],
                    task[1],
                    officer,
                    self.orders[order],
                )
        if event == "adminDispatchFailed":
            if (
                order not in self.orders
                or order in self.dispatched
                or self.targets[order] != task[1]
                or self.orders[order] != row.get("kind")
            ):
                metrics.errors["unlinked administrative rejection"] += 1
            else:
                self.counts["rejected requests"] += 1
        if event == "adminProgress" and (order not in self.orders or order not in self.dispatched):
            metrics.errors["unlinked administrative progress"] += 1
        if event in ("adminDispatched", "adminLateVerified", "adminVerified"):
            if order not in self.targets or self.targets[order] != row.get("targetId"):
                metrics.errors["administrative target mismatch"] += 1
                return False
            if event == "adminDispatched":
                if order not in self.orders or row.get("kind") != self.orders[order]:
                    metrics.errors["unlinked administrative dispatch"] += 1
                    return False
                if order in self.dispatched:
                    metrics.errors["duplicate administrative dispatch"] += 1
                self.dispatched.add(order)
                self.starts[order] = now
            elif order not in self.dispatched:
                metrics.errors["undispatched administrative result"] += 1
                return False
            elif order in self.orders or order in self.incomplete:
                if row.get("kind") != self.orders.get(order, self.incomplete.get(order)):
                    metrics.errors["administrative target mismatch"] += 1
                    return False
                self.resolved.add(task)
                if now is not None and self.starts[order] is not None:
                    metrics.measure("adminCompletionSeconds", now - self.starts[order])
                if order in self.retries and (current, index) in self.evidence:
                    self.recoveries.add(order)
        if event == "adminOrder":
            self.targets[current, index] = row.get("targetId")
            if row.get("targetId") is not None and (
                type(row["targetId"]) is not int
                or row["targetId"] <= 0
                or row.get("doneBefore") is not False
            ):
                metrics.errors["missing task precondition"] += 1
            if row.get("retry") is True:
                prior = current, row.get("previousOrder")
                if (
                    prior in self.incomplete
                    and self.incomplete[prior] == row.get("kind")
                    and self.targets.get(prior) == row.get("targetId")
                ):
                    del self.incomplete[prior]
                    self.retries.add((current, index))
                    self.counts["retried orders"] += 1
                else:
                    self.counts["unlinked retries"] += 1
                    metrics.errors["unlinked administrative retry"] += 1
            if task[1] is not None and (
                task in self.resolved
                or any(
                    prior[0] == current and self.targets.get(prior) == task[1]
                    for prior in chain(self.orders, self.incomplete)
                )
            ):
                metrics.errors["duplicate administrative assignment"] += 1
            self.orders[current, index] = row.get("kind")
        elif event == "adminLateVerified":
            if order not in self.incomplete or self.incomplete[order] != row.get("kind"):
                metrics.errors["unlinked administrative event"] += 1
            else:
                del self.incomplete[order]
                self.verified.add(order)
        elif event == "adminEnd" and order in self.orders:
            self.incomplete[order] = self.orders.pop(order)
        elif event in (
            "adminVerified",
            "adminUnverified",
            "adminOwner",
            "adminDispatched",
            "adminDeferred",
        ):
            if (
                order not in self.orders
                or row.get("kind", self.orders[order]) != self.orders[order]
            ):
                metrics.errors["unlinked administrative event"] += 1
            elif event == "adminVerified":
                del self.orders[order]
                self.verified.add(order)
            elif event in ("adminUnverified", "adminDeferred"):
                self.incomplete[order] = self.orders.pop(order)
        return True

    def summarize(self, errors):
        assigned = {(order[0], self.targets[order] or order[1]) for order in self.acknowledged}
        resumed = {
            (order[0], self.targets[order] or order[1])
            for order in self.retries & self.acknowledged
        }
        self.counts.update(
            {
                "tasks discovered": len(self.jobs),
                "tasks assigned": len(assigned),
                "tasks completed": len(self.resolved.intersection(self.jobs))
                if self.jobs
                else len(self.verified),
                "tasks interrupted": len(self.interrupted)
                if self.jobs
                else self.counts["adminInterrupted"],
                "tasks resumed": len(resumed),
                "tasks reassigned": len(self.reassigned)
                if self.jobs
                else self.counts["adminReassigned"],
                "duplicate assignments prevented": self.counts["adminDuplicatePrevented"],
                "recovery attempts": len(self.retries & self.dispatched),
                "confirmed recoveries": len(self.recoveries & self.verified),
                "unverified assignments": len(self.unverified_orders),
                "remaining unfinished work": sum(
                    state not in ("completed", "cancelled", "expired")
                    for state in self.jobs.values()
                ),
            }
        )
        self.counts.setdefault("player overrides", 0)
        self.counts["verified targets"] = len(self.verified)
        self.counts["verified without team acknowledgement"] = len(
            self.verified - self.acknowledged
        )
        self.counts["unresolved orders"] = len(self.orders) + len(self.incomplete)
        self.counts["acknowledged orders"] = len(self.acknowledged)
        self.counts["duplicate assignments"] = errors["duplicate administrative assignment"]
        return self.counts


def navigation(rows, admin, metrics):
    states, attempts = Counter(), []
    stalls, actions, accepted, goals, arrivals = {}, Counter(), Counter(), set(), set()
    approached, completed, checked = set(), set(), set()
    delays, places = [], Counter()
    mode = None
    coverage, revisits, interrupted, preempted, gains = {}, set(), set(), set(), {}
    fireteams, farthest = Counter(), None
    queries = failed = unknown = 0
    for row in rows:
        event, session = row["event"], row["session"]
        if event == "snapshot" and "autonomy" in row:
            mode = row["autonomy"]
        elif event == "shadowTick":
            metrics.measure("meanSquadMs", row.get("meanSquadMs"))
        elif event == "spatialCoverage":
            keys = (
                "regions",
                "partial",
                "explored",
                "gaps",
                "visited",
                "frontiers",
                "blocked",
                "connections",
                "unroofed",
                "measured",
            )
            if (
                all(type(row.get(k)) is int and row[k] >= 0 for k in keys)
                and row["regions"] == row["partial"] + row["explored"]
            ):
                detail = (
                    "connectors",
                    "slopeDirections",
                    "exterior",
                    "uncertain",
                    "transitions",
                    "buildings",
                    "surveyedBuildings",
                    "conflictDirections",
                    "disagreements",
                    "reconciled",
                    "reopened",
                    "retryDue",
                    "capacityReached",
                    "knownInteriorComplete",
                )
                coverage[session] = {
                    k: row[k] for k in keys + detail if type(row.get(k)) is int and row[k] >= 0
                }
        elif event == "spatialVisit":
            visit = session, row.get("episode")
            if visit in revisits and isinstance(row.get("added"), bool):
                gains[visit] = row["added"]
        elif event == "adminRouteCheck":
            queries += 1
            unknown += row.get("known") is not True
        elif event == "adminEligible":
            checked.add((session, row.get("targetId")))
        elif event == "adminVerified" and (session, row["seq"]) in admin.evidence:
            completed.add((session, row["orderSeq"], row["observedOwner"]))
        elif event == "adminRouteDeferred":
            failed += 1
            states[row.get("reason", "route deferred")] += 1
        elif event in ("adminPathUnavailable", "adminObstruction", "adminProgressResumed"):
            states[event] += 1
        elif event == "navigation":
            state, action = row.get("state"), row.get("action")
            states[state] += 1
            metrics.measure("stallSeconds", row.get("stallSeconds"))
            if not observations.valid_index(row.get("episode")):
                continue
            key = session, row["episode"]
            actor, now = row.get("id"), row["gameSeconds"]
            point = row.get("origin")
            if state == "accepted" and action == "explore":
                if key not in goals and row.get("side") in (1, 2):
                    fireteams[row["side"]] += 1
                goals.add(key)
            if row.get("responsibility") == "explore" and key in goals and key not in arrivals:
                if state == "arrived" and key not in interrupted:
                    arrivals.add(key)
                    distance = row.get("playerDistanceCm")
                    if finite(distance) and distance >= 0:
                        farthest = distance if farthest is None else max(farthest, distance)
                    if row.get("revisit") is True:
                        revisits.add(key)
                elif state in (
                    "native replacement",
                    "suspended",
                    "player interruption",
                    "local work observed",
                    "administrative dispatch",
                    "route unavailable",
                    "squad engaged",
                    "exhausted",
                    "ended short",
                    "resume unavailable",
                    "menu",
                    "session ended",
                    "arrival unconfirmed",
                ):
                    interrupted.add(key)
                    if state == "player interruption":
                        preempted.add(key)
            if state == "stall":
                stalls[key] = dict(
                    actor=actor,
                    at=now,
                    order=row.get("orderSeq"),
                    attempted=False,
                    responsibility=row.get("responsibility"),
                    accepted=None,
                    command=row.get("commandFrame"),
                )
                if isinstance(point, list) and len(point) == 3 and all(map(finite, point)):
                    places[session, actor, *(round(x / 100) for x in point)] += 1
            t = stalls.get(key)
            if not t or t.get("closed"):
                continue
            if state == "attempted":
                t["attempted"] = True
                actions[action] += 1
            elif (
                state == "request sent"
                and t["attempted"]
                and action == "activity refresh"
                and actor == t["actor"]
            ):
                t["refresh"] = now
            elif state == "accepted" and t["attempted"]:
                t["accepted"] = now
                accepted[action] += 1
            elif actor == t["actor"] and state in (
                "progress restored",
                "arrived",
                "activity complete",
            ):
                gained = any(
                    finite(row.get(k)) and row[k] > 18 for k in ("gainCm", "segmentGainCm")
                )
                if gained and finite(row.get("displacementCm")) and row["displacementCm"] > 15:
                    if "refresh" in t and now > t["refresh"]:
                        t["afterRefresh"] = True
                    if "progress" not in t and t["accepted"] is not None and now > t["accepted"]:
                        t["progress"] = now - t["at"]
                        delays.append(t["progress"])
                        metrics.measure("recoverySeconds", t["progress"])
                if state == "activity complete" and ("progress" in t or t.get("afterRefresh")):
                    t["complete"] = t["closed"] = True
            elif actor == t["actor"] and state in (
                "player interruption",
                "native replacement",
                "native override",
                "segment changed",
                "suspended",
                "destination changed",
                "exhausted",
                "ended short",
                "no safe action",
                "movement phase ended",
                "observation ended",
                "recovery unavailable",
                "waiting",
                "menu",
            ):
                t["closed"] = True
                t["preempted"] = state == "player interruption"
                t["failed"] = state in (
                    "exhausted",
                    "ended short",
                    "no safe action",
                    "recovery unavailable",
                )
        elif event == "adminOrder":
            approached.add((session, row.get("targetId")))
            metrics.measure("discoveryToOrderSeconds", row.get("discoverySeconds"))
            metrics.measure("opportunityToOrderSeconds", row.get("opportunitySeconds"))
            metrics.measure("commandToOrderSeconds", row.get("commandAge"))
            metrics.measure("routeLengthCm", row.get("pathLength"))
            attempts.append(
                {
                    k: row[k]
                    for k in (
                        "seq",
                        "targetId",
                        "kind",
                        "destination",
                        "preferredOfficer",
                        "automatic",
                        "retry",
                        "team",
                        "pathLength",
                    )
                    if k in row
                }
            )
            key = row["session"], row["seq"]
            attempts[-1].update(
                dispatched=key in admin.dispatched,
                acknowledged=key in admin.acknowledged,
                verified=key in admin.verified,
                owner=admin.owners.get(key),
            )
    tracked = {
        (session, t["order"], t["actor"])
        for (session, _), t in stalls.items()
        if t["accepted"] is not None and t["order"]
    }
    commands = Counter(
        (session, t["actor"], t["command"])
        for (session, _), t in stalls.items()
        if t["command"] is not None
    )
    native = [
        t
        for t in stalls.values()
        if t["responsibility"]
        in (
            "formation",
            "clearing",
            "move",
            "stack",
            "search",
            "report",
            "restrain",
            "collect",
            "door",
            "landmark",
        )
    ]
    located = places.total()
    recovery = dict(
        nativeStalls=len(native),
        nativeProgress=sum("progress" in t or "afterRefresh" in t for t in native),
        refreshRequests=sum("refresh" in t for t in stalls.values()),
        progressAfterRefresh=sum("afterRefresh" in t for t in stalls.values()),
        nativeComplete=sum(bool(t.get("complete")) for t in native),
        failed=sum(bool(t.get("failed")) for t in stalls.values()),
        stalls=len(stalls),
        attempted=sum(t["attempted"] for t in stalls.values()),
        accepted=sum(t["accepted"] is not None for t in stalls.values()),
        attemptsByAction=actions,
        acceptedByAction=accepted,
        progress=len(delays),
        medianSeconds=median(delays) if delays else None,
        repeatedCommandStalls=commands.total() - len(commands) if commands else None,
        matchedOrders=len(tracked),
        completedOrders=sum(order in completed for order in tracked),
        preempted=sum(bool(t.get("preempted")) for t in stalls.values()),
        locatedStalls=located,
        repeatedLocations=located - len(places),
        repeatedRate=1 - len(places) / located if places else None,
    )
    tasks = admin.summarize(metrics.errors)
    tasks["abandoned"] = sum(
        state in ("unavailable", "cancelled", "expired") for state in admin.jobs.values()
    )
    return dict(
        states=states,
        orders=attempts,
        tasks=tasks,
        recovery=recovery,
        mode=mode,
        tracked=bool(mode or stalls),
        queries=queries,
        deferred=failed,
        unknown=unknown,
        deferredRate=failed / (queries - unknown) if queries > unknown else None,
        eligible=len(checked),
        orderedEligible=len(checked & approached),
        exploration=dict(
            accepted=len(goals),
            arrived=len(arrivals),
            interrupted=len(interrupted),
            preempted=len(preempted),
            revisited=len(revisits),
            coverage=coverage,
            fireteams=dict(fireteams),
            farthestArrivalCm=farthest,
            measuredRevisits=len(gains),
            addedCoverage=sum(gains.values()),
        ),
    )
