/++
 + Waiter queues, timer heap, MPSC publish accumulator, and lifecycle record
 + ring used by the fiber scheduler.
 +/
module ant_fibers.queues;

import antfarm : PayloadBody;
import ant_fibers.cacheline;
import ant_fibers.task : FiberTask;
import ant_fibers.types;
import core.atomic;
import core.memory : GC;
import core.sync.mutex : Mutex;
import core.thread : Thread;

align(64) private struct PublishDrainControl
{
    shared int gate;
    ubyte[60] padding;
}
static assert(PublishDrainControl.sizeof == cacheLineSize);

align(64) private struct RecordRingControl
{
    shared ulong tail; // next ticket; fetch_add by emitters
    ubyte[56] tailPadding;
    shared ulong head; // next ticket to consume; retirement gate holder
    ubyte[56] headPadding;
}
static assert(RecordRingControl.sizeof == 2 * cacheLineSize);

/// Intrusive FIFO of waiting tasks through waitNext/waitPrev. The owning
/// container serializes every operation with its lock; `owner` tags each
/// member so the waiter can unlink itself after any wake.
package struct WaiterQueue
{
    FiberTask head;
    FiberTask tail;
    size_t length;

    void pushBack(FiberTask task, Object owner) nothrow @nogc
    {
        assert(task.waitOwner is null);
        task.waitOwner = owner;
        task.waitNext = null;
        task.waitPrev = tail;
        if (tail !is null) tail.waitNext = task;
        else head = task;
        tail = task;
        ++length;
    }

    void unlink(FiberTask task) nothrow @nogc
    {
        auto prev = task.waitPrev;
        auto next = task.waitNext;
        if (prev !is null) prev.waitNext = next;
        else head = next;
        if (next !is null) next.waitPrev = prev;
        else tail = prev;
        task.waitNext = null;
        task.waitPrev = null;
        task.waitOwner = null;
        --length;
    }

    /// Unlink members oldest first until `limit` claims succeed. Members that
    /// another waker already claimed are dropped: their own resume finds them
    /// unlinked. Winners return as a chain through waitNext; each stays
    /// suspended until its WAKE, so the chain is stable after the lock drops.
    FiberTask claimFront(size_t limit, out size_t claimed) nothrow @nogc
    {
        FiberTask first, last;
        while (claimed < limit && head !is null)
        {
            auto task = head;
            unlink(task);
            if (!task.claimCurrentWait(WaitCause.signalled)) continue;
            if (last !is null) last.waitNext = task;
            else first = task;
            last = task;
            ++claimed;
        }
        return first;
    }
}

/// Fibers parked on application signals (`FiberDomain.await`). Waiters of
/// one signal share a bucket in a mutex-striped map; FiberEvent and
/// FiberSemaphore keep their own queues instead. The mutexes are deliberately
/// off the Ant Farm hot path: waits and notifications are scheduler events.
final class WaitSet
{
    private enum stripeBits = 6;
    private enum stripeCount = 1 << stripeBits;

    private Mutex[stripeCount] mutexes;
    private WaiterQueue[Signal][stripeCount] buckets;

    this()
    {
        foreach (ref m; mutexes) m = new Mutex;
    }

    private static size_t stripe(Signal signal) nothrow @nogc
    {
        return cast(size_t)(signal * 0x9E37_79B9_7F4A_7C15UL) >> (64 - stripeBits);
    }

    /// Link the running `task` under `task.waitSignal` and arm its wait
    /// in one step under the stripe lock, returning the armed word. A signal
    /// is an edge with no state to recheck, so the wait must not count in
    /// `FiberDomain.waiting` before delivery can find it: a caller that waits
    /// for that count and then signals would otherwise lose the signal. The
    /// bucket exists before the task is tagged, so a failed allocation leaves
    /// nothing linked or armed.
    package ulong linkArmed(FiberTask task)
    {
        immutable signal = task.waitSignal;
        immutable s = stripe(signal);
        synchronized (mutexes[s])
        {
            auto p = signal in buckets[s];
            if (p is null)
            {
                buckets[s][signal] = WaiterQueue.init;
                p = signal in buckets[s];
            }
            p.pushBack(task, this);
            return task.armWait();
        }
    }

    /// Claim every waiter of `signal`. Each is unlinked under the stripe lock,
    /// so a waiter woken by another cause (which unlinks itself) never edits
    /// the returned chain, and a later wait of the same signal starts a new
    /// bucket. `count` receives the number of claims won.
    package FiberTask claimAll(Signal signal, out size_t count)
    {
        immutable s = stripe(signal);
        synchronized (mutexes[s])
        {
            auto p = signal in buckets[s];
            if (p is null) return null;
            auto chain = p.claimFront(size_t.max, count);
            buckets[s].remove(signal);
            return chain;
        }
    }

    /// The waiter itself, after it resumes: unlink if a signal did not.
    package void unlink(FiberTask task)
    {
        immutable signal = task.waitSignal;
        immutable s = stripe(signal);
        synchronized (mutexes[s])
        {
            if (task.waitOwner !is this) return;
            auto p = signal in buckets[s];
            assert(p !is null);
            p.unlink(task);
            if (p.length == 0) buckets[s].remove(signal);
        }
    }
}

package struct TimerEntry
{
    long deadlineTicks;
    ulong sequence;
    FiberTask task;
    ulong waitWord; // the armed wait this timer may claim
}

/// Managed timer registry. Expiration is polled by lane workers; the nearest
/// deadline is handed to threadpool so an idle worker wakes precisely for it.
final class TimerSet
{
    private Mutex mutex;
    // The heap is storage[0 .. count]. An explicit count keeps the block
    // across removals; shrinking a slice would make the next append copy the
    // entire heap into a new block.
    package TimerEntry[] storage;
    private size_t count;

    @property private inout(TimerEntry)[] entries() inout return nothrow @nogc
    {
        return storage[0 .. count];
    }
    // The heap top's deadline, long.max when empty. Written under the mutex
    // whenever the top can change; read without it so an idle poll and the
    // pre-park deadline query take no lock. A stale read races exactly as
    // the locked read did: a later top only wakes early, and an insert that
    // becomes the top after the read raises `noteTimerArmed`.
    private shared long earliestTicks = long.max;

    private void publishEarliest() nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(earliestTicks,
            entries.length != 0 ? entries[0].deadlineTicks : long.max);
    }

    /// The earliest armed deadline, or long.max; lock-free and possibly stale.
    @property long earliest() const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(earliestTicks);
    }

    this() { mutex = new Mutex; }

    private static bool before(ref const TimerEntry a, ref const TimerEntry b)
        nothrow @nogc
    {
        return a.deadlineTicks < b.deadlineTicks
            || (a.deadlineTicks == b.deadlineTicks && a.sequence < b.sequence);
    }

    private void swapEntries(size_t a, size_t b) nothrow @nogc
    {
        auto tmp = entries[a];
        entries[a] = entries[b];
        entries[b] = tmp;
        entries[a].task.timerIndex = a;
        entries[b].task.timerIndex = b;
    }

    private void siftUp(size_t i) nothrow @nogc
    {
        while (i != 0)
        {
            immutable parent = (i - 1) / 2;
            if (!before(entries[i], entries[parent])) break;
            swapEntries(i, parent);
            i = parent;
        }
    }

    private void siftDown(size_t i) nothrow @nogc
    {
        while (true)
        {
            immutable left = i * 2 + 1;
            if (left >= entries.length) break;
            immutable right = left + 1;
            size_t child = left;
            if (right < entries.length && before(entries[right], entries[left]))
                child = right;
            if (!before(entries[child], entries[i])) break;
            swapEntries(i, child);
            i = child;
        }
    }

    /// Returns true when the new entry became the earliest deadline.
    bool insert(FiberTask task, long deadlineTicks, ulong sequence,
        ulong waitWord)
    {
        synchronized (mutex)
        {
            assert(task.timerIndex == size_t.max);
            if (count == storage.length)
                storage.length = count < 8 ? 8 : count * 2;
            task.timerIndex = count;
            storage[count++] = TimerEntry(deadlineTicks, sequence, task,
                waitWord);
            siftUp(task.timerIndex);
            publishEarliest();
            return task.timerIndex == 0;
        }
    }

    private FiberTask removeAt(size_t i) nothrow @nogc
    {
        auto removed = entries[i].task;
        immutable last = entries.length - 1;
        if (i != last)
        {
            entries[i] = entries[last];
            entries[i].task.timerIndex = i;
        }
        storage[last] = TimerEntry.init; // the GC scans the whole block
        count = last;
        removed.timerIndex = size_t.max;
        if (i < entries.length)
        {
            if (i != 0 && before(entries[i], entries[(i - 1) / 2]))
                siftUp(i);
            else
                siftDown(i);
        }
        publishEarliest();
        return removed;
    }

    bool remove(FiberTask task) nothrow @nogc
    {
        mutex.lock_nothrow();
        scope (exit) mutex.unlock_nothrow();
        immutable i = task.timerIndex;
        if (i >= entries.length || entries[i].task !is task) return false;
        removeAt(i);
        return true;
    }

    /// Pop the earliest entry if it has expired. The caller claims
    /// `waitWord` after the mutex drops: the word names the exact wait this
    /// timer was armed for, so a claim that lost to another waker (whose
    /// waiter may already wait again) fails instead of ending a later wait.
    bool takeExpired(long nowTicks, out FiberTask task, out ulong waitWord)
        nothrow @nogc
    {
        mutex.lock_nothrow();
        scope (exit) mutex.unlock_nothrow();
        if (count == 0 || storage[0].deadlineTicks > nowTicks)
            return false;
        waitWord = storage[0].waitWord;
        task = removeAt(0);
        return true;
    }

    bool nextDeadline(out long ticks) nothrow @nogc
    {
        ticks = earliest;
        return ticks != long.max;
    }
}

/// FIFO chain detached from a PublishAccumulator. Nodes are linked
/// oldest-first through queueNext and exclusively owned by the holder until
/// requeued with putBackChain.
package struct PublishChain
{
    FiberTask first;
    FiberTask last;
    size_t length;
}

/// Intrusive MPSC staging area used to amortize Ant Farm publication. Push is
/// a single atomic exchange plus a release store: no allocation, no capacity
/// failure, no CAS retry loop. Draining is gated to one consumer at a time
/// (a contended drain is a cheap empty result, not a spin) and unlinks nodes
/// with plain loads/stores once the chain is private.
final class PublishAccumulator
{
    private PublishDrainControl* drainControl;
    private shared(FiberTask) head;
    private FiberTask tail; // consumer-side marker; drain gate held
    private FiberTask stub; // dedicated empty-queue marker node
    private shared long queued;

    this()
    {
        drainControl = allocateCacheLine!PublishDrainControl();
        stub = new FiberTask;
        tail = stub;
        atomicStore!(MemoryOrder.raw)(head, cast(shared(FiberTask)) stub);
    }

    ~this() nothrow @nogc { freeCacheLine(drainControl); }

    void push(FiberTask task) nothrow @nogc
    {
        // Count before the node becomes visible so a fast drainer can never
        // pull `queued` negative; a transient overcount is harmless.
        atomicFetchAdd!(MemoryOrder.rel)(queued, 1L);
        atomicStore!(MemoryOrder.raw)(task.queueNext, cast(shared(FiberTask)) null);
        auto prev = cast(FiberTask) atomicExchange!(MemoryOrder.acq_rel)(
            &head, cast(shared(FiberTask)) task);
        atomicStore!(MemoryOrder.rel)(prev.queueNext, cast(shared(FiberTask)) task);
    }

    /// Detach up to `maximum` tasks in FIFO order. Returns empty when the
    /// queue is empty, when another consumer holds the drain gate, or when a
    /// producer's link store is still in flight; all three resolve by
    /// retrying.
    package PublishChain stealChain(size_t maximum) nothrow @nogc
    {
        PublishChain chain;
        if (maximum == 0) return chain;
        int expected = 0;
        if (!cas!(MemoryOrder.acq, MemoryOrder.raw)(
                &drainControl.gate, expected, 1))
            return chain;
        scope (exit) atomicStore!(MemoryOrder.rel)(drainControl.gate, 0);
        while (chain.length < maximum)
        {
            auto t = tail;
            auto next = cast(FiberTask) atomicLoad!(MemoryOrder.acq)(t.queueNext);
            if (t is stub)
            {
                if (next is null) break; // empty
                tail = next;
                t = next;
                next = cast(FiberTask) atomicLoad!(MemoryOrder.acq)(t.queueNext);
            }
            if (next is null)
            {
                // t may be the final node, or its producer has exchanged head
                // but not yet linked t.queueNext.
                if (t !is cast(FiberTask) atomicLoad!(MemoryOrder.acq)(head))
                    break; // link in flight; retry on a later drain
                // Rotate the stub through head to detach the final node.
                atomicStore!(MemoryOrder.raw)(stub.queueNext, cast(shared(FiberTask)) null);
                auto prev = cast(FiberTask) atomicExchange!(MemoryOrder.acq_rel)(
                    &head, cast(shared(FiberTask)) stub);
                atomicStore!(MemoryOrder.rel)(prev.queueNext, cast(shared(FiberTask)) stub);
                next = cast(FiberTask) atomicLoad!(MemoryOrder.acq)(t.queueNext);
                if (next is null) break; // unreachable; stay consistent
            }
            tail = next;
            atomicStore!(MemoryOrder.raw)(t.queueNext, cast(shared(FiberTask)) null);
            if (chain.first is null)
                chain.first = t;
            else
                atomicStore!(MemoryOrder.raw)(chain.last.queueNext, cast(shared(FiberTask)) t);
            chain.last = t;
            ++chain.length;
        }
        if (chain.length != 0)
            atomicFetchSub!(MemoryOrder.rel)(queued, cast(long) chain.length);
        return chain;
    }

    /// Requeue a previously stolen chain (or its unpublished suffix) at the
    /// newest end, preserving order. One atomic exchange for the whole chain.
    package void putBackChain(FiberTask first, FiberTask last, size_t count) nothrow @nogc
    {
        if (first is null) return;
        atomicFetchAdd!(MemoryOrder.rel)(queued, cast(long) count);
        atomicStore!(MemoryOrder.raw)(last.queueNext, cast(shared(FiberTask)) null);
        auto prev = cast(FiberTask) atomicExchange!(MemoryOrder.acq_rel)(
            &head, cast(shared(FiberTask)) last);
        atomicStore!(MemoryOrder.rel)(prev.queueNext, cast(shared(FiberTask)) first);
    }

    @property size_t length() nothrow @nogc
    {
        immutable n = atomicLoad!(MemoryOrder.acq)(queued);
        return n < 0 ? 0 : cast(size_t) n;
    }
}

/// Forward range of one-word bodies over a detached snapshot of stolen tasks.
/// It is passed to Ant Farm's common-header/fixed-length write overload, so
/// sizing is arithmetic and does not evaluate each task body.
package struct TaskBodySnapshotRange
{
    private FiberTask[] tasks;

    @property bool empty() nothrow @nogc
    {
        return tasks.length == 0;
    }

    @property PayloadBody front() nothrow @nogc @system
    {
        return (&tasks[0].payloadWord)[0 .. 1];
    }

    void popFront() nothrow @nogc
    {
        tasks = tasks[1 .. $];
    }

    @property TaskBodySnapshotRange save() nothrow @nogc @system
    {
        return this;
    }

    @property size_t length() const pure nothrow @nogc @safe
    {
        return tasks.length;
    }
}

/// Ordered, allocation-free MPSC publication for the task's four reusable
/// lifecycle nodes. The aligned head is a raw word; task roots remain installed
/// until every emitted node and the completion have both been drained.
version (unittest)
    /// Scheduling seam: runs on the emitting thread after it takes a record
    /// ticket and before it publishes the record.
    package __gshared void function(FiberLifecycleKind) nothrow @nogc
        recordAfterTicketHook;

/// One lifecycle record by value. The failure reference lives in the ring's
/// separate scanned array; this struct sits in unscanned memory.
private struct RecordSlot
{
    shared ulong stamp; // lap marker: `t` free for ticket t, `t + 1` published
    FiberLifecycleKind kind;
    FiberOutcome outcome;
    CancellationResult cancellation;
    CancellationDisposition disposition;
    TaskHandle task;
}

/// Bounded multi-producer, single-consumer ring of lifecycle records, with
/// the per-slot stamps of a bounded MPMC queue. Emitters never see it full:
/// admission reserves every record's slot in the domain's budget first, so
/// a ticket's slot was consumed a lap earlier. The stamp acquire orders that
/// consumption's clearing before the emitter's writes.
///
/// Record data is in a NO_SCAN block so a large ring adds nothing to marking.
/// Its `TaskHandle` points at a task object the domain retains (roots or
/// recycle pool) for its whole lifetime; only `failures` needs scanning.
package final class RecordRing
{
    private RecordRingControl* control;
    private RecordSlot* slots;
    private Throwable[] failures;
    private size_t mask;

    this(size_t capacity)
    {
        assert(capacity != 0 && (capacity & (capacity - 1)) == 0);
        control = allocateCacheLine!RecordRingControl();
        slots = cast(RecordSlot*) GC.calloc(capacity * RecordSlot.sizeof,
            GC.BlkAttr.NO_SCAN);
        foreach (i; 0 .. capacity)
            atomicStore!(MemoryOrder.raw)(slots[i].stamp, cast(ulong) i);
        failures = new Throwable[capacity];
        mask = capacity - 1;
    }

    ~this() nothrow @nogc { freeCacheLine(control); }

    @property size_t capacity() const nothrow @nogc { return mask + 1; }

    void emit(FiberLifecycleKind kind, TaskHandle task, FiberOutcome outcome,
        CancellationResult cancellation, CancellationDisposition disposition,
        Throwable failure) nothrow @nogc
    {
        immutable t = atomicFetchAdd!(MemoryOrder.raw)(control.tail, 1UL);
        version (unittest)
            if (recordAfterTicketHook !is null)
                recordAfterTicketHook(kind);
        auto slot = &slots[t & mask];
        // The previous lap was consumed (reservations bound the tickets in
        // flight); this waits out only its stamp store.
        while (atomicLoad!(MemoryOrder.acq)(slot.stamp) != t)
            Thread.yield();
        slot.kind = kind;
        slot.outcome = outcome;
        slot.cancellation = cancellation;
        slot.disposition = disposition;
        slot.task = task;
        failures[t & mask] = failure;
        atomicStore!(MemoryOrder.rel)(slot.stamp, t + 1);
    }

    /// Consumer: copy the oldest record if it is published. False at an empty
    /// ring or at a slot whose emitter has its ticket but has not published.
    bool front(out FiberLifecycleEvent event) nothrow @nogc
    {
        immutable h = atomicLoad!(MemoryOrder.raw)(control.head);
        auto slot = &slots[h & mask];
        if (atomicLoad!(MemoryOrder.acq)(slot.stamp) != h + 1)
            return false;
        event = FiberLifecycleEvent(h + 1, slot.kind, slot.task, slot.outcome,
            slot.cancellation, slot.disposition, failures[h & mask]);
        return true;
    }

    /// Consumer: retire the record `front` returned and free its slot for
    /// the next lap.
    void popFront() nothrow @nogc
    {
        immutable h = atomicLoad!(MemoryOrder.raw)(control.head);
        auto slot = &slots[h & mask];
        slot.task = TaskHandle.init;
        failures[h & mask] = null; // the ring must not retain exceptions
        atomicStore!(MemoryOrder.rel)(slot.stamp, h + capacity);
        atomicStore!(MemoryOrder.rel)(control.head, h + 1);
    }

    /// Records ticketed and not yet consumed, including ones still being
    /// written.
    @property size_t length() const nothrow @nogc
    {
        immutable h = atomicLoad!(MemoryOrder.acq)(control.head);
        immutable t = atomicLoad!(MemoryOrder.acq)(control.tail);
        return cast(size_t)(t - h);
    }
}
