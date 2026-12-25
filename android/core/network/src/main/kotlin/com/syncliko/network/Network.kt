package com.syncliko.network

import java.util.TreeMap
import java.util.TreeSet

data class Member(val key: Id, val role: Role, val name: String, val os: String, val addedBy: Id)

/** Why a change to a network didn't happen. */
enum class Refused {
    /** This device may not do that here. */
    NOT_ALLOWED,
    /** The network can't take more statements. Only a new one helps. */
    FULL,
    NO_SUCH_DEVICE,
    /** Android Keystore didn't sign. It fails now and then; trying again helps. */
    KEY_FAILED,
}

internal class RefusedException(val why: Refused) : Exception(why.name)

/** Who belongs to a network: a pure function of its statements (§3). The same rule as docs/network/model.py. */
internal class Network private constructor(val id: Id) {
    private val all = TreeMap<Id, Statement>()
    private var latest: View? = null

    /** What the statements say now. */
    val view: View get() = latest ?: View(id, all).also { latest = it }
    val statements: Collection<Statement> get() = all.values
    val size: Int get() = all.size
    val isFull: Boolean get() = all.size >= MAX_STATEMENTS || all.values.count { it.isAdd } >= MAX_ADDS
    val digest: Id get() = Id(sha256(*all.keys.map { it.bytes }.toTypedArray()))

    private fun put(s: Statement): Id {
        all[s.id] = s
        latest = null
        return s.id
    }

    /** Takes over what is new and proves itself, whoever brings it, in any order. Returns the new ones. */
    fun take(incoming: Iterable<Statement>): Set<Id> {
        var pending = incoming.filter { it.net == id && it.id !in all }
        val taken = mutableSetOf<Id>()
        while (true) {
            // Only what may count is kept, so nobody can fill the store with statements that don't.
            val (now, later) = view.let { v -> pending.partition(v::mayBeKept) }
            pending = later
            val before = taken.size
            for (s in now) {
                val spki = (if (s.body is Body.Start) s else all[s.via])?.entry?.spki
                // A removal has to arrive also when there is no room for another device.
                if ((if (s.isAdd) isFull else all.size >= MAX_STATEMENTS) || spki == null || s.id in taken || !s.isSignedBy(spki)) continue
                taken += put(s)
            }
            if (taken.size == before) return taken
        }
    }

    /** A person paired a device here, or said that an orphan is theirs. */
    fun add(signer: Identity, spki: ByteArray, role: Role, name: String, os: String): Id {
        if (isFull) throw RefusedException(Refused.FULL)
        val view = view
        val me = signer.key
        if (view.role(me) != Role.FULL) throw RefusedException(Refused.NOT_ALLOWED)
        val key = Id.ofKey(spki)
        val after = view.removals.filter { view.targets(it, key) }.map { it.id }.toSet()
        val via = view.via(me) ?: throw RefusedException(Refused.NOT_ALLOWED)
        return put(Statement.add(signer, id, via, spki, role, after, name, os))
    }

    /** A person removed devices here. [keys] are all that shouldn't stay: the app has shown who would. */
    fun remove(signer: Identity, keys: Set<Id>): Id {
        if (all.size >= MAX_STATEMENTS) throw RefusedException(Refused.FULL)
        val view = view
        val me = signer.key
        // Also a device that was thrown out or made limited: a thief who strikes first could otherwise not be removed any more.
        val wasFull = view.wasEverFull(me)
        if (!wasFull && !(keys == setOf(me) && view.knows(me))) throw RefusedException(Refused.NOT_ALLOWED)
        val (targets, keep) = if (wasFull) view.cut(keys) else keys to emptySet()
        val via = view.via(me) ?: throw RefusedException(Refused.NOT_ALLOWED)
        return put(Statement.remove(signer, id, via, targets, keep))
    }

    /** What a peer that isn't a member (yet) in our view gets: what our own membership rests on, and why the peer is out. */
    fun proof(me: Id, peer: Id): List<Statement> {
        val need = TreeSet<Id>()
        all.values.filter { it.entry?.key == me }.mapTo(need) { it.id }
        view.removals.filter { view.targets(it, peer) || view.targets(it, me) }.mapTo(need) { it.id }
        return withRoots(need, all).mapNotNull { all[it] }
    }

    companion object {
        const val MAX_ADDS = 256
        const val MAX_STATEMENTS = 1024

        /** For a device that was just paired and knows only the id. It is filled by [take]. */
        fun unknown(id: Id) = Network(id)

        fun start(signer: Identity, name: String, os: String): Network =
            Statement.start(signer, name, os).let { s -> Network(s.id).apply { put(s) } }

        /** Adds everything that [ids] hang on, up to the start. */
        private fun withRoots(ids: TreeSet<Id>, all: Map<Id, Statement>): TreeSet<Id> {
            do { val grew = ids.addAll(ids.mapNotNull { all[it]?.via }) } while (grew)
            return ids
        }
    }

    class View(private val net: Id, private val all: Map<Id, Statement>) {
        /** Entries that ever made their device full, removals aside. */
        private val ever = TreeSet<Id>()
        private val known = mutableSetOf<Id>()
        val removals: List<Statement>
        /** Entries that hold. */
        private val valid = TreeSet<Id>()
        val members: Map<Id, Member>

        private fun keyOf(entry: Id): Id? = all[entry]?.entry?.key

        init {
            if (net in all) { ever += net; valid += net }
            // 1. Everybody who was ever let in as full. A statement counts only under one of its signer's own entries, so pairing
            //    a device again doesn't revive what its key signed before.
            val adds = all.values.filter { it.isAdd }
            do { val grew = ever.addAll(adds.filter { it.entry?.role == Role.FULL && it.id !in ever && maySign(it) }.map { it.id }) } while (grew)
            ever.mapNotNullTo(known, ::keyOf)
            adds.filter(::maySign).mapNotNullTo(known) { it.entry?.key }
            // 2. Every removal by one of them counts, for good.
            removals = all.values.filter { it.body is Body.Remove && (maySign(it) || leaves(it)) }
            // 3. Additions that hold, grown from the start, so two devices can't hold each other up.
            do { val grew = valid.addAll(adds.filter { it.id !in valid && isBacked(it) }.map { it.id }) } while (grew)
            // 4. Members have one that nothing ended.
            val found = TreeMap<Id, Member>()
            for (id in valid) {
                val s = all.getValue(id)
                if (endedBy(s).isNotEmpty()) continue
                val e = s.entry ?: continue
                val old = found[e.key]
                if (old == null || old.role < e.role) found[e.key] = memberOf(e, s)
            }
            members = found
        }

        private fun memberOf(e: Statement.Entry, s: Statement) = Member(e.key, e.role, e.name, e.os, s.by)

        private fun maySign(s: Statement) = s.via in ever && keyOf(s.via) == s.by && s.via != s.id

        private fun leaves(s: Statement) =
            s.body is Body.Remove && s.body.targets == setOf(s.by) && s.by in known && keyOf(s.via) == s.by

        fun mayBeKept(s: Statement) = s.body is Body.Start && s.id == net || maySign(s) || leaves(s)

        fun targets(removal: Statement, key: Id) = removal.body is Body.Remove && key in removal.body.targets

        private fun endedBy(entry: Statement): List<Statement> {
            val key = entry.entry?.key ?: return emptyList()
            val after = (entry.body as? Body.Add)?.after.orEmpty()
            return removals.filter { targets(it, key) && it.id !in after }
        }

        private fun isBacked(add: Statement): Boolean {
            if (add.via !in valid) return false
            val root = all.getValue(add.via)
            val e = root.entry ?: return false
            return e.key == add.by && e.role == Role.FULL && endedBy(root).all { it.body is Body.Remove && add.id in it.body.keep }
        }

        /** The entry by which [key] signs: one that holds, else any that ever made it full, else (to leave) whichever it has. */
        fun via(key: Id): Id? {
            val own = ever.filter { keyOf(it) == key }
            return own.firstOrNull { it in valid && endedBy(all.getValue(it)).isEmpty() } ?: own.firstOrNull()
                ?: all.values.firstOrNull { it.entry?.key == key }?.id
        }

        /**
         * The targets and `keep` of a removal of [keys]. Only what the others stand on is kept: anything else the removed ones
         * signed may hide a device nobody has seen.
         */
        fun cut(keys: Set<Id>): Pair<Set<Id>, Set<Id>> {
            val need = TreeSet<Id>()
            valid.filterTo(need) { id -> keyOf(id).let { it in members && it !in keys } && endedBy(all.getValue(id)).isEmpty() }
            val adds = withRoots(need, all).mapNotNull { all[it] }.filter { it.isAdd }
            val targets = keys + adds.map { it.by }.filter { it !in members }
            return targets to adds.filter { it.by in targets }.map { it.id }.toSet()
        }

        /** Let in once, never removed, and still out because the device that added them is. The app asks "Are these yours?". */
        val orphans: List<Member> get() = all.values.mapNotNull { s ->
            s.entry?.takeIf { e -> e.key in known && e.key !in members && removals.none { targets(it, e.key) } }?.let { memberOf(it, s) }
        }.distinctBy { it.key }

        /** Everybody a removal names, unless let in again. */
        val removed: Set<Id> get() = removals.flatMap { (it.body as? Body.Remove)?.targets.orEmpty() }.toSet() - members.keys

        fun role(key: Id): Role? = members[key]?.role

        /** Named in the statements at all, removed or not. */
        fun knows(key: Id) = key in known

        fun wasEverFull(key: Id) = ever.any { keyOf(it) == key }

        fun entry(key: Id): Statement.Entry? = all.values.firstNotNullOfOrNull { s -> s.entry?.takeIf { it.key == key } }

        /** Who removed [key], for the message on the removed device. */
        fun removedBy(key: Id): Id? = removals.firstOrNull { targets(it, key) }?.by
    }
}
