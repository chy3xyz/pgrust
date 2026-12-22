use core::alloc::Layout;
use core::cell::UnsafeCell;
use std::sync::OnceLock;

use lwlock::{main_lock, LWLock, BUFFER_MAPPING_LWLOCK_OFFSET, NUM_BUFFER_PARTITIONS};
use types_error::{ErrorLocation, PgResult, ERROR};
use types_hash::hsearch::{HASHCTL, HASH_DIRSIZE};
use types_storage::buf::buftag;

// Dense open-addressed replacement for C's dynahash buffer table (van de Meent
// RFC, upstream-unshipped-ideas #2): 24-byte contiguous entries, linear probe,
// ~1 pointer chase per warm lookup vs dynahash's 4. Stalled upstream on C's
// non-resizable shared memory; ours is process-local and grows per partition
// under the exclusive partition lock. External behavior (tag equality, insert
// collision return, delete error surface, partition-lock contract) is C-exact.
#[repr(C)]
#[derive(Clone, Copy)]
struct BufferLookupEnt {
    key: buftag,
    id: i32,
}

const _: () = assert!(core::mem::size_of::<BufferLookupEnt>() == 24);

// key.blockNum == InvalidBlockNumber marks an empty slot; BufTableInsert's
// blockNum assert is load-bearing for this sentinel (C asserts it too).
const EMPTY_BLOCK: u32 = types_core::InvalidBlockNumber;

/// Owns one partition's 24-byte entry array. Its allocation is 64-byte
/// aligned (preserving the original cache-line alignment), sized for `cap`
/// slots, and freed on drop; a failed allocation leaves no partial state
/// behind.
struct EntryArray {
    ptr: *mut BufferLookupEnt,
    cap: usize,
    layout: Layout,
}

/// Fallible layout for an aligned entry array. `Layout::array` can fail for
/// an absurd capacity; callers surface it as the same OOM error C reports for
/// a refused allocator request rather than panicking.
fn entries_layout(cap: usize) -> Option<Layout> {
    Layout::array::<BufferLookupEnt>(cap)
        .ok()?
        .align_to(64)
        .ok()
}

impl EntryArray {
    /// Allocates an empty partition array of `cap` slots, or `None` if the
    /// layout is invalid or the allocator refuses (C: NULL from the table's
    /// allocator; callers raise dynahash's ERRCODE_OUT_OF_MEMORY surfaces).
    fn alloc_empty(cap: usize) -> Option<EntryArray> {
        let layout = entries_layout(cap)?;
        // SAFETY: layout is non-zero; entries are plain-old-data and every
        // slot is initialized to the EMPTY_BLOCK sentinel below before the
        // array is published.
        unsafe {
            let ptr = std::alloc::alloc(layout) as *mut BufferLookupEnt;
            if ptr.is_null() {
                return None;
            }
            for ent in core::slice::from_raw_parts_mut(ptr, cap) {
                ent.key.blockNum = EMPTY_BLOCK;
            }
            Some(EntryArray { ptr, cap, layout })
        }
    }

    fn as_slice(&self) -> &[BufferLookupEnt] {
        // SAFETY: ptr was allocated for `cap` initialized entries and lives
        // as long as `self`; shared access is serialized by the partition lock
        // (or postmaster-only crash reset with all children dead).
        unsafe { core::slice::from_raw_parts(self.ptr, self.cap) }
    }

    fn as_mut_slice(&mut self) -> &mut [BufferLookupEnt] {
        // SAFETY: ptr was allocated for `cap` initialized entries and is
        // borrowed mutably through &mut self.
        unsafe { core::slice::from_raw_parts_mut(self.ptr, self.cap) }
    }
}

impl Drop for EntryArray {
    fn drop(&mut self) {
        // SAFETY: ptr came from `std::alloc::alloc(self.layout)` and is
        // deallocated exactly once by this owning Drop.
        unsafe { std::alloc::dealloc(self.ptr as *mut u8, self.layout) };
    }
}

struct Partition {
    entries: EntryArray,
    mask: u32,
    count: u32,
    grow_at: u32,
}

impl Partition {
    fn entries(&self) -> &[BufferLookupEnt] {
        self.entries.as_slice()
    }

    /// Exclusive partition lock (or postmaster-only crash reset) required.
    fn entries_mut(&mut self) -> &mut [BufferLookupEnt] {
        self.entries.as_mut_slice()
    }
}

/// The partition table is published once at startup; per-partition LWLocks
/// serialize all post-publication access. Each cell is only borrowed as `&mut`
/// while its partition's exclusive lock is held (or during the single-threaded
/// crash reset), so distinct partitions never alias exclusive borrows.
struct PartitionTable {
    parts: Box<[UnsafeCell<Partition>]>,
}

// SAFETY(Send+Sync): every access to a Partition after publication happens
// under that index's partition LWLock (shared read / exclusive mutate), or in
// the postmaster-only crash reset after all children are dead. The raw entry
// allocation has no thread affinity; the lock protocol is the exclusion.
unsafe impl Send for PartitionTable {}
unsafe impl Sync for PartitionTable {}

static PARTITIONS: OnceLock<PartitionTable> = OnceLock::new();

#[inline]
fn partitions() -> &'static PartitionTable {
    match PARTITIONS.get() {
        Some(p) => p,
        None => table_uninit(),
    }
}

#[cold]
#[inline(never)]
fn table_uninit() -> ! {
    panic!("bufmgr: InitBufTable (buf_table.c) not called")
}

#[inline]
fn partition_index(hashcode: u32) -> usize {
    (hashcode % NUM_BUFFER_PARTITIONS as u32) as usize
}

/// Shared view of the partition selected by `hashcode`; caller holds that
/// partition's LWLock (shared or exclusive).
#[inline]
fn partition_shared(hashcode: u32) -> &'static Partition {
    let cell = &partitions().parts[partition_index(hashcode)];
    // SAFETY: caller holds at least the shared partition LWLock, excluding the
    // exclusive-lock mutation/grow path; the table is process-lifetime.
    unsafe { &*cell.get() }
}

/// Exclusive view of the partition selected by `hashcode`; caller holds that
/// partition's LWLock exclusively (or is the postmaster-only crash reset).
#[inline]
fn partition_exclusive(hashcode: u32) -> &'static mut Partition {
    let cell = &partitions().parts[partition_index(hashcode)];
    // SAFETY: caller holds the exclusive partition LWLock, so no other
    // reference to this partition exists; distinct indices have distinct
    // cells/locks.
    unsafe { &mut *cell.get() }
}

#[cold]
#[inline(never)]
fn oom_error(message: String, func: &'static str) -> Box<types_error::PgError> {
    Box::new(
        types_error::PgError::new(ERROR, message)
            .with_sqlstate(types_error::ERRCODE_OUT_OF_MEMORY)
            .with_error_location(ErrorLocation::new(file!(), line!() as i32, func)),
    )
}

// Fault-injection seam: while set, an entry-array allocation is refused the
// way a null std::alloc return would be, so the out-of-memory surface is
// testable without a real out-of-memory condition.
#[cfg(test)]
pub(crate) static ENTRIES_ALLOC_FAIL: core::sync::atomic::AtomicBool =
    core::sync::atomic::AtomicBool::new(false);

/// Test probe: (count, grow_at) of the partition `hashcode` selects. The
/// caller holds that partition's lock.
#[cfg(test)]
pub(crate) fn partition_fill(hashcode: u32) -> (u32, u32) {
    let part = partition_shared(hashcode);
    (part.count, part.grow_at)
}

/// `None` when the allocator refuses (C: a NULL from the table's allocator;
/// the callers raise dynahash's ERRCODE_OUT_OF_MEMORY surfaces, never panic).
fn alloc_entries(cap: usize) -> Option<EntryArray> {
    let refused = {
        #[cfg(test)]
        {
            ENTRIES_ALLOC_FAIL.load(core::sync::atomic::Ordering::Relaxed)
        }
        #[cfg(not(test))]
        {
            false
        }
    };
    if refused {
        return None;
    }
    EntryArray::alloc_empty(cap)
}

// C sizeof(BufferLookupEnt) (buf_table.c:27): BufferTag (5 * 4) + int id.
const C_SIZEOF_BUFFER_LOOKUP_ENT: usize = 24;

/// BufTableShmemSize (buf_table.c:41): dynahash's estimate for `size`
/// BufferLookupEnt entries.
pub fn BufTableShmemSize(size: i32) -> PgResult<usize> {
    dynahash::hash_estimate_size(size as i64, C_SIZEOF_BUFFER_LOOKUP_ENT)
}

/// InitBufTable (buf_table.c): size = NBuffers + NUM_BUFFER_PARTITIONS.
pub fn InitBufTable(size: i32) -> PgResult<()> {
    // buf_table.c:62 ShmemInitHash: the table's ShmemIndex row at dynahash's
    // header + directory size (shmem.c:332-380).
    let mut info = HASHCTL::new();
    info.dsize = dynahash::hash_select_dirsize(size as i64);
    info.max_dsize = info.dsize;
    shmem::ShmemInitStruct(
        "Shared Buffer Lookup Table",
        dynahash::hash_get_shared_size(&info, HASH_DIRSIZE),
    )?;
    let base = main_lock(BUFFER_MAPPING_LWLOCK_OFFSET as usize) as *const LWLock
        as *mut lwlock::LWLockPadded;
    PARTITION_BASE.store(base, core::sync::atomic::Ordering::Release);

    let cap = partition_cap_for(size);
    let nparts = NUM_BUFFER_PARTITIONS as usize;
    let layout = Layout::array::<Partition>(nparts)
        .map_err(|_| oom_error("out of memory".to_string(), "InitBufTable"))?;
    let mut parts: Vec<UnsafeCell<Partition>> = Vec::new();
    parts.try_reserve_exact(nparts).map_err(|_| {
        oom_error(
            format!(
                "not enough shared memory for data structure \"Shared Buffer Lookup Table\" ({} bytes requested)",
                layout.size()
            ),
            "InitBufTable",
        )
    })?;
    for _ in 0..nparts {
        // dynahash.c:610-617 hash_create: the preallocated element pool. A
        // failure drops the `parts` built so far (freeing every EntryArray).
        let Some(entries) = alloc_entries(cap) else {
            return Err(oom_error("out of memory".to_string(), "InitBufTable"));
        };
        parts.push(UnsafeCell::new(Partition {
            entries,
            mask: (cap - 1) as u32,
            count: 0,
            grow_at: (cap - cap / 4) as u32,
        }));
    }
    let table = PartitionTable {
        parts: parts.into_boxed_slice(),
    };
    if PARTITIONS.set(table).is_err() {
        return Err(Box::new(
            types_error::PgError::new(ERROR, "bufmgr: buffer lookup table initialized twice")
                .with_error_location(ErrorLocation::new(file!(), line!() as i32, "InitBufTable")),
        ));
    }
    Ok(())
}

/// Per-partition slot count InitBufTable sizes for `size` entries; also the
/// floor BufTableShrinkToFit halves down to.
fn partition_cap_for(size: i32) -> usize {
    let per_part = (size.max(0) as usize / NUM_BUFFER_PARTITIONS as usize) + 1;
    (per_part * 2).next_power_of_two().max(16)
}

// FxHash-family mix over the 20 tag bytes (rule 9: FxHash for internal
// tables); replaces dynahash's hash_bytes. The value is internal-only — it
// feeds partition selection and slot placement, nothing persists it.
const FX_K: u64 = 0x517c_c1b7_2722_0a95;

#[inline]
pub fn BufTableHashCode(tag: &buftag) -> u32 {
    // Serialize the repr(C) tag fields in memory order (five native-endian
    // u32s, size-asserted in types_storage) without raw-pointer reads; this
    // is byte-identical to reading the 20 bytes unaligned on every target.
    let mut raw = [0u8; 20];
    raw[0..4].copy_from_slice(&tag.spcOid.to_ne_bytes());
    raw[4..8].copy_from_slice(&tag.dbOid.to_ne_bytes());
    raw[8..12].copy_from_slice(&tag.relNumber.to_ne_bytes());
    raw[12..16].copy_from_slice(&(tag.forkNum as i32).to_ne_bytes());
    raw[16..20].copy_from_slice(&tag.blockNum.to_ne_bytes());
    let a = u64::from_ne_bytes([
        raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
    ]);
    let b = u64::from_ne_bytes([
        raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
    ]);
    let c = u32::from_ne_bytes([raw[16], raw[17], raw[18], raw[19]]) as u64;
    let mut h = a.wrapping_mul(FX_K);
    h = (h.rotate_left(5) ^ b).wrapping_mul(FX_K);
    h = (h.rotate_left(5) ^ c).wrapping_mul(FX_K);
    (h ^ (h >> 32)) as u32
}

// C indexes the bare MainLWLockArray global; cache the partition slice base at
// init so the hit path is load+index, not an OnceLock re-check per lookup.
static PARTITION_BASE: core::sync::atomic::AtomicPtr<lwlock::LWLockPadded> =
    core::sync::atomic::AtomicPtr::new(core::ptr::null_mut());

#[inline]
pub fn BufMappingPartitionLock(hashcode: u32) -> &'static LWLock {
    let base = PARTITION_BASE.load(core::sync::atomic::Ordering::Relaxed);
    if base.is_null() {
        return main_lock(
            (BUFFER_MAPPING_LWLOCK_OFFSET as u32 + hashcode % NUM_BUFFER_PARTITIONS as u32)
                as usize,
        );
    }
    // SAFETY: base points at MainLWLockArray[BUFFER_MAPPING_LWLOCK_OFFSET..],
    // NUM_BUFFER_PARTITIONS entries, process lifetime; index is in range.
    unsafe { &(*base.add(partition_index(hashcode))).lock }
}

// Slot placement uses the hash bits above the 7 partition bits so a
// partition's entries don't collide on their shared low bits.
#[inline]
fn ideal_slot(hashcode: u32, mask: u32) -> u32 {
    (hashcode >> 7) & mask
}

/// Crash-cycle reset. Postmaster-only choreography (children dead), so no
/// locks are taken — and unlike dynahash there are no freelist spinlocks a
/// crashed backend could have died holding.
pub(crate) fn BufTableResetAfterCrash() {
    for i in 0..NUM_BUFFER_PARTITIONS as u32 {
        let part = partition_exclusive(i);
        for ent in part.entries_mut() {
            ent.key.blockNum = EMPTY_BLOCK;
        }
        part.count = 0;
    }
}

/// Caller holds the partition lock (shared or better).
pub fn BufTableLookup(tag: &buftag, hashcode: u32) -> PgResult<i32> {
    let part = partition_shared(hashcode);
    let entries = part.entries();
    let mask = part.mask;
    let mut slot = ideal_slot(hashcode, mask);
    loop {
        let ent = &entries[slot as usize];
        if ent.key.blockNum == EMPTY_BLOCK {
            return Ok(-1);
        }
        if ent.key == *tag {
            return Ok(ent.id);
        }
        slot = (slot + 1) & mask;
    }
}

/// -1 on success, existing id on collision; partition lock held exclusively.
pub fn BufTableInsert(tag: &buftag, hashcode: u32, buf_id: i32) -> PgResult<i32> {
    debug_assert!(buf_id >= 0);
    debug_assert!(tag.blockNum != types_core::InvalidBlockNumber);
    let part = partition_exclusive(hashcode);
    if part.count + 1 > part.grow_at {
        grow(part)?;
    }
    let mask = part.mask;
    let mut slot = ideal_slot(hashcode, mask);
    {
        let entries = part.entries_mut();
        loop {
            let ent = &mut entries[slot as usize];
            if ent.key.blockNum == EMPTY_BLOCK {
                ent.key = *tag;
                ent.id = buf_id;
                break;
            }
            if ent.key == *tag {
                return Ok(ent.id);
            }
            slot = (slot + 1) & mask;
        }
    }
    part.count += 1;
    Ok(-1)
}

/// Doubles the partition. A refused allocation leaves the partition exactly
/// as it was and is C's HASH_ENTER failure on the shared table:
/// dynahash.c:1094-1096 ereport(ERROR, ERRCODE_OUT_OF_MEMORY,
/// "out of shared memory") — the caller's partition lock is released by the
/// abort path (LWLockReleaseAll), as after C's longjmp.
#[cold]
#[inline(never)]
fn grow(part: &mut Partition) -> PgResult<()> {
    let new_cap = (part.mask as usize + 1) * 2;
    let Some(mut new_entries) = alloc_entries(new_cap) else {
        return Err(oom_error(
            "out of shared memory".to_string(),
            "BufTableInsert",
        ));
    };
    rehash_into(part, new_entries.as_mut_slice(), new_cap);
    let old = core::mem::replace(&mut part.entries, new_entries);
    drop(old);
    Ok(())
}

/// Moves every entry of `part` into `new_entries` (`new_cap` slots, empty)
/// and updates the partition metadata; the old array is freed by dropping the
/// EntryArray returned from `core::mem::replace`. Exclusive partition lock
/// held.
fn rehash_into(part: &mut Partition, new_entries: &mut [BufferLookupEnt], new_cap: usize) {
    let new_mask = (new_cap - 1) as u32;
    for ent in part.entries() {
        if ent.key.blockNum == EMPTY_BLOCK {
            continue;
        }
        let mut slot = ideal_slot(BufTableHashCode(&ent.key), new_mask);
        loop {
            let dst = &mut new_entries[slot as usize];
            if dst.key.blockNum == EMPTY_BLOCK {
                dst.key = ent.key;
                dst.id = ent.id;
                break;
            }
            slot = (slot + 1) & new_mask;
        }
    }
    part.mask = new_mask;
    part.grow_at = (new_cap - new_cap / 4) as u32;
}

/// Relocation's in-place mapping move: the entry for `tag` must name
/// `old_id`; it names `new_id` afterwards. False when no such entry exists
/// (the caller reports hash table corruption). Exclusive partition lock held.
pub(crate) fn BufTableSetId(tag: &buftag, hashcode: u32, old_id: i32, new_id: i32) -> bool {
    let part = partition_exclusive(hashcode);
    let mask = part.mask;
    let entries = part.entries_mut();
    let mut slot = ideal_slot(hashcode, mask);
    loop {
        let ent = &mut entries[slot as usize];
        if ent.key.blockNum == EMPTY_BLOCK {
            return false;
        }
        if ent.key == *tag {
            if ent.id != old_id {
                return false;
            }
            ent.id = new_id;
            return true;
        }
        slot = (slot + 1) & mask;
    }
}

/// Halves partitions left sparse by a pool shrink: each partition, under its
/// exclusive lock, halves while under a quarter full and above the capacity
/// InitBufTable would give `size` entries. A refused allocation keeps the
/// partition as it is. Returns the number of halvings.
pub(crate) fn BufTableShrinkToFit(size: i32) -> PgResult<u32> {
    let floor = partition_cap_for(size);
    let mut halvings = 0u32;
    for i in 0..NUM_BUFFER_PARTITIONS as u32 {
        let lock = BufMappingPartitionLock(i);
        lwlock::LWLockAcquire(
            lock,
            lwlock::LW_EXCLUSIVE,
            init_small::globals::MyProcNumber(),
        )?;
        let part = partition_exclusive(i);
        loop {
            let cap = part.mask as usize + 1;
            let half = cap / 2;
            if half < floor || part.count as usize * 4 >= cap {
                break;
            }
            let Some(mut new_entries) = alloc_entries(half) else {
                break;
            };
            rehash_into(part, new_entries.as_mut_slice(), half);
            let old = core::mem::replace(&mut part.entries, new_entries);
            drop(old);
            halvings += 1;
        }
        lwlock::LWLockRelease(lock)?;
    }
    Ok(halvings)
}

/// Test probe: total slots across all partitions.
#[cfg(test)]
pub(crate) fn total_capacity() -> usize {
    (0..NUM_BUFFER_PARTITIONS as u32)
        .map(|i| partition_shared(i).mask as usize + 1)
        .sum()
}

/// Caller holds the partition lock exclusively.
pub fn BufTableDelete(tag: &buftag, hashcode: u32) -> PgResult<()> {
    let part = partition_exclusive(hashcode);
    let mask = part.mask;
    let mut slot = ideal_slot(hashcode, mask);
    {
        let entries = part.entries_mut();
        loop {
            let ent = &entries[slot as usize];
            if ent.key.blockNum == EMPTY_BLOCK {
                return Err(Box::new(
                    types_error::PgError::new(ERROR, "shared buffer hash table corrupted")
                        .with_error_location(ErrorLocation::new(
                            file!(),
                            line!() as i32,
                            "BufTableDelete",
                        )),
                ));
            }
            if ent.key == *tag {
                break;
            }
            slot = (slot + 1) & mask;
        }
        // Backward-shift deletion (linear probing has no tombstones): pull
        // forward any entry whose ideal slot lies cyclically at-or-before the
        // hole, preserving every probe chain.
        let mut hole = slot;
        let mut j = slot;
        loop {
            j = (j + 1) & mask;
            let ent = &entries[j as usize];
            if ent.key.blockNum == EMPTY_BLOCK {
                break;
            }
            let ideal = ideal_slot(BufTableHashCode(&ent.key), mask);
            if (j.wrapping_sub(ideal) & mask) >= (j.wrapping_sub(hole) & mask) {
                let moved = entries[j as usize];
                entries[hole as usize] = moved;
                hole = j;
            }
        }
        entries[hole as usize].key.blockNum = EMPTY_BLOCK;
    }
    part.count -= 1;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The safe field-serialized hash must equal the original C-layout raw
    /// byte reads (five native-endian u32s, no padding) for every tag shape.
    #[test]
    fn hash_matches_c_layout_raw_reads() {
        let tags = [
            buftag {
                spcOid: 1663,
                dbOid: 5,
                relNumber: 16_384,
                forkNum: types_core::ForkNumber::MAIN_FORKNUM,
                blockNum: 42,
            },
            buftag {
                spcOid: 0xDEAD_BEEF,
                dbOid: 0,
                relNumber: 0xFFFF_FFFF,
                forkNum: types_core::ForkNumber::INIT_FORKNUM,
                blockNum: 0xFFFF_FFFE,
            },
            buftag {
                spcOid: 1664,
                dbOid: 1,
                relNumber: 12_345,
                forkNum: types_core::ForkNumber::InvalidForkNumber,
                blockNum: types_core::InvalidBlockNumber,
            },
        ];
        for tag in tags {
            // SAFETY: buftag is repr(C), 20 bytes with no padding
            // (types_storage size-asserts it); reads stay inside the object.
            let (a, b, c) = unsafe {
                let p = &tag as *const buftag as *const u8;
                (
                    core::ptr::read_unaligned(p as *const u64),
                    core::ptr::read_unaligned(p.add(8) as *const u64),
                    core::ptr::read_unaligned(p.add(16) as *const u32) as u64,
                )
            };
            let mut expected = a.wrapping_mul(FX_K);
            expected = (expected.rotate_left(5) ^ b).wrapping_mul(FX_K);
            expected = (expected.rotate_left(5) ^ c).wrapping_mul(FX_K);
            let expected = (expected ^ (expected >> 32)) as u32;
            assert_eq!(BufTableHashCode(&tag), expected, "tag={tag:?}");
        }
    }
}
