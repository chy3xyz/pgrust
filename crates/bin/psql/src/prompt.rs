//! `simple_prompt` / `simple_prompt_extended` from common/sprompt.c:
//! prompt on `/dev/tty` when available, otherwise prompt on stderr and read
//! stdin; with `echo=false`, disable terminal echo (termios) while reading,
//! then restore it and emit a newline. Reads a line, strips trailing CR/LF,
//! and returns an empty string on EOF/error. Never logs what was read.

use std::io::{Read, Write};
#[cfg(unix)]
use std::os::fd::AsRawFd;

/// Locate the terminal used by `simple_prompt`: `/dev/tty` read/write when a
/// controlling terminal is present.
#[cfg(unix)]
fn open_tty() -> Option<(std::fs::File, std::fs::File)> {
    use std::fs::OpenOptions;
    let r = OpenOptions::new().read(true).open("/dev/tty").ok()?;
    let w = OpenOptions::new().write(true).open("/dev/tty").ok()?;
    Some((r, w))
}

/// True when an interactive controlling terminal can be used for prompts
/// (used to decide whether an encrypted TLS key may prompt).
pub fn have_tty() -> bool {
    #[cfg(unix)]
    {
        open_tty().is_some()
    }
    #[cfg(not(unix))]
    {
        use std::io::IsTerminal;
        std::io::stdin().is_terminal()
    }
}

/// Read one line from `input` (without trailing CR/LF) after writing
/// `prompt` to `output`. On Unix, terminal echo is disabled around the read
/// when `echo` is false. Returns an empty string on EOF.
#[cfg(unix)]
fn prompt_line<R: Read + AsRawFd, W: Write>(
    prompt: &str,
    echo: bool,
    input: &mut R,
    output: &mut W,
) -> String {
    let fd = input.as_raw_fd();
    // SAFETY: `fd` is a live descriptor borrowed from `input`; termios is
    // only read into a local and written back with the saved value. /dev/tty
    // or stdin may not be a terminal, in which case tcgetattr fails and we
    // treat it as a plain line read. The blocking read loop between the
    // disable/restore calls uses safe Rust I/O.
    unsafe {
        let mut orig: libc::termios = std::mem::zeroed();
        let is_tty = !echo && libc::tcgetattr(fd, &mut orig) == 0;
        if is_tty {
            let mut t = orig;
            t.c_lflag &= !(libc::ECHO as libc::tcflag_t);
            let _ = libc::tcsetattr(fd, libc::TCSAFLUSH, &t);
        }
        let _ = output.write_all(prompt.as_bytes());
        let _ = output.flush();
        let mut line = Vec::new();
        let mut b = [0u8; 1];
        loop {
            match input.read(&mut b) {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    line.push(b[0]);
                    if b[0] == b'\n' {
                        break;
                    }
                }
            }
        }
        if is_tty {
            let _ = libc::tcsetattr(fd, libc::TCSAFLUSH, &orig);
        }
        if !echo {
            let _ = output.write_all(b"\n");
            let _ = output.flush();
        }
        while matches!(line.last(), Some(b'\n') | Some(b'\r')) {
            line.pop();
        }
        String::from_utf8_lossy(&line).into_owned()
    }
}

#[cfg(not(unix))]
fn prompt_line<R: Read, W: Write>(
    prompt: &str,
    echo: bool,
    input: &mut R,
    output: &mut W,
) -> String {
    let _ = output.write_all(prompt.as_bytes());
    let _ = output.flush();
    let mut line = Vec::new();
    let mut b = [0u8; 1];
    loop {
        match input.read(&mut b) {
            Ok(0) | Err(_) => break,
            Ok(_) => {
                line.push(b[0]);
                if b[0] == b'\n' {
                    break;
                }
            }
        }
    }
    if !echo {
        let _ = output.write_all(b"\n");
        let _ = output.flush();
    }
    while matches!(line.last(), Some(b'\n') | Some(b'\r')) {
        line.pop();
    }
    String::from_utf8_lossy(&line).into_owned()
}

/// Prompt for a line; echoes off when `echo` is false (passwords).
pub fn simple_prompt(prompt: &str, echo: bool) -> String {
    #[cfg(unix)]
    {
        if let Some((mut r, mut w)) = open_tty() {
            return prompt_line(prompt, echo, &mut r, &mut w);
        }
        let mut input = std::io::stdin();
        let mut output = std::io::stderr();
        prompt_line(prompt, echo, &mut input, &mut output)
    }
    #[cfg(not(unix))]
    {
        let mut input = std::io::stdin();
        let mut output = std::io::stderr();
        prompt_line(prompt, echo, &mut input, &mut output)
    }
}
