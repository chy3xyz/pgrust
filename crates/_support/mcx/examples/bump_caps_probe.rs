use mcx::{Allocator, MemoryContext};
use std::{alloc::Layout, time::Instant};
#[global_allocator]
static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;

fn parse_usize(args: &[String], i: usize, what: &str) -> Result<usize, String> {
    args.get(i)
        .ok_or_else(|| format!("usage: bump_caps_probe SIZE CAP ITERS (missing {what})"))?
        .parse::<usize>()
        .map_err(|e| format!("invalid {what}: {e}"))
}

fn main() -> Result<(), String> {
    let args: Vec<String> = std::env::args().collect();
    let size = parse_usize(&args, 1, "SIZE")?;
    let cap = parse_usize(&args, 2, "CAP")?;
    let iters = parse_usize(&args, 3, "ITERS")?;
    let parent = MemoryContext::new_bump("parent");
    let mut ctx = parent.new_child_bump_with_max_block_size("probe", cap);
    let layout = Layout::from_size_align(size, 8).map_err(|e| format!("invalid layout: {e}"))?;
    let start = Instant::now();
    for _ in 0..iters / 65536 {
        let mcx = ctx.mcx();
        for _ in 0..65536 {
            let p =
                Allocator::allocate(&mcx, layout).map_err(|_| "allocation failed".to_string())?;
            // SAFETY: every measured allocation has at least one writable byte.
            unsafe {
                (p.as_ptr() as *mut u8).write_volatile(1);
            }
            let mut address = p.as_ptr() as *mut u8 as usize;
            // SAFETY: the empty barrier preserves the pointer without touching memory.
            unsafe {
                std::arch::asm!("/* {0} */", inout(reg) address, options(nomem, nostack, preserves_flags));
            }
            let _ = address;
        }
        ctx.reset();
    }
    println!(
        "ns_per_alloc={:.6}",
        start.elapsed().as_nanos() as f64 / (iters / 65536 * 65536) as f64
    );
    Ok(())
}
