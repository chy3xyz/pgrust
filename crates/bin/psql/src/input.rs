//! Input sources: stdin, script files (-f, \i), and a small interactive
//! line editor with history (arrows/backspace/Ctrl-C/Ctrl-D) — deliberately
//! dependency-free per repo convention. Tab completion is out of scope
//! (increment 1); tabs insert literally.

use std::io::{BufRead, BufReader, Read, Write};

enum Source {
    /// Process stdin. `as_file` is true for `-f -`, where C's process_file
    /// sets pset.inputfile = "<stdin>" (so \prompt uses the file-script path).
    Stdin {
        reader: BufReader<std::io::Stdin>,
        as_file: bool,
    },
    File {
        reader: BufReader<std::fs::File>,
        path: String,
    },
}

fn src_read_line(reader: &mut BufReader<std::io::Stdin>) -> Option<String> {
    let mut s = String::new();
    match reader.read_line(&mut s) {
        Ok(0) | Err(_) => None,
        Ok(_) => {
            while s.ends_with('\n') || s.ends_with('\r') {
                s.pop();
            }
            Some(s)
        }
    }
}

impl Source {
    fn read_line(&mut self) -> Option<String> {
        let mut s = String::new();
        let n = match self {
            Source::Stdin { reader, .. } => return src_read_line(reader),
            Source::File { reader, .. } => reader.read_line(&mut s),
        };
        match n {
            Ok(0) | Err(_) => None,
            Ok(_) => {
                while s.ends_with('\n') || s.ends_with('\r') {
                    s.pop();
                }
                Some(s)
            }
        }
    }
}

pub struct InputStack {
    sources: Vec<Source>,
    history: Vec<String>,
}

impl InputStack {
    pub fn empty() -> Self {
        InputStack {
            sources: Vec::new(),
            history: Vec::new(),
        }
    }

    pub fn stdin() -> Self {
        InputStack {
            sources: vec![Source::Stdin {
                reader: BufReader::new(std::io::stdin()),
                as_file: false,
            }],
            history: Vec::new(),
        }
    }

    pub fn files(paths: &[String]) -> Result<Self, String> {
        let mut sources = Vec::new();
        // Stack pops from the end: push in reverse order.
        for p in paths.iter().rev() {
            if p == "-" {
                sources.push(Source::Stdin {
                    reader: BufReader::new(std::io::stdin()),
                    as_file: true,
                });
            } else {
                let p = pg_path::canonicalize_path(p);
                let f = std::fs::File::open(&p).map_err(|e| format!("{p}: {}", io_errmsg(&e)))?;
                sources.push(Source::File {
                    reader: BufReader::new(f),
                    path: p,
                });
            }
        }
        Ok(InputStack {
            sources,
            history: Vec::new(),
        })
    }

    /// Push an include file (\i) on top of the stack.
    pub fn push_file(&mut self, path: &str) -> Result<(), String> {
        self.push_include(path, false)
    }

    /// Push an include file, optionally resolved relative to the currently
    /// executing script (\ir / \include_relative). Mirrors command.c's
    /// process_file(use_relative_path).
    pub fn push_include(&mut self, path: &str, relative: bool) -> Result<(), String> {
        let mut path = pg_path::canonicalize_path(path);
        if relative && !path.starts_with('/') {
            if let Some(cur) = self.current_inputfile() {
                if cur != "<stdin>" {
                    let parent = std::path::Path::new(&cur)
                        .parent()
                        .map(|p| p.to_string_lossy().into_owned())
                        .filter(|p| !p.is_empty())
                        .unwrap_or_else(|| ".".to_string());
                    path = pg_path::canonicalize_path(&format!("{parent}/{path}"));
                }
            }
        }
        let f = std::fs::File::open(&path).map_err(|e| format!("{path}: {}", io_errmsg(&e)))?;
        self.sources.push(Source::File {
            reader: BufReader::new(f),
            path,
        });
        Ok(())
    }

    /// C's pset.inputfile for the current source (\i / -f): the canonical
    /// script path, "<stdin>" for `-f -`, or None for plain stdin.
    pub fn current_inputfile(&self) -> Option<String> {
        match self.sources.last() {
            Some(Source::File { path, .. }) => Some(path.clone()),
            Some(Source::Stdin { as_file, .. }) if *as_file => Some("<stdin>".to_string()),
            _ => None,
        }
    }

    /// Interactive line-editor history entries (oldest first).
    pub fn history(&self) -> &[String] {
        &self.history
    }

    /// Pop the exhausted top source. Returns true if sources remain.
    pub fn pop(&mut self) -> bool {
        self.sources.pop();
        !self.sources.is_empty()
    }

    /// One line from the current (top) source only; None at its EOF (COPY
    /// data never runs past the file or \i include that carries it).
    pub fn read_line_current(&mut self) -> Option<String> {
        self.sources.last_mut()?.read_line()
    }

    /// True when the current (top) source is the process's stdin.
    pub fn current_is_stdin(&self) -> bool {
        matches!(self.sources.last(), Some(Source::Stdin { .. }))
    }

    /// True when C's pset.inputfile would be non-NULL for the current source:
    /// any `-f`/`\i` file, including `-f -` (whose inputfile is "<stdin>").
    pub fn current_is_inputfile(&self) -> bool {
        match self.sources.last() {
            Some(Source::File { .. }) => true,
            Some(Source::Stdin { as_file, .. }) => *as_file,
            None => false,
        }
    }

    /// gets_fromFile(stdin) for \prompt: read a line from the process's stdin
    /// source. If this InputStack already owns a buffered stdin source (a
    /// script piped on stdin or `-f -`), read through that buffer so lines
    /// aren't lost or reordered; otherwise read process stdin directly.
    pub fn read_prompt_stdin_line(&mut self) -> Option<String> {
        for src in self.sources.iter_mut() {
            if let Source::Stdin { reader, .. } = src {
                return src_read_line(reader);
            }
        }
        let mut s = String::new();
        match std::io::stdin().read_line(&mut s) {
            Ok(0) | Err(_) => None,
            Ok(_) => {
                while s.ends_with('\n') || s.ends_with('\r') {
                    s.pop();
                }
                Some(s)
            }
        }
    }

    /// Raw process-stdin bytes for `\copy ... from pstdin` (or a short read).
    pub fn read_stdin_raw(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        for src in self.sources.iter_mut() {
            if let Source::Stdin { reader, .. } = src {
                return reader.read(buf);
            }
        }
        std::io::stdin().read(buf)
    }

    /// Plain line read from the current (top) source; None at its EOF.
    pub fn read_line_raw(&mut self) -> Option<String> {
        loop {
            let src = self.sources.last_mut()?;
            match src.read_line() {
                Some(l) => return Some(l),
                None => {
                    // Only auto-pop nested sources; the bottom source's EOF
                    // is the caller's EOF.
                    if self.sources.len() > 1 {
                        self.sources.pop();
                        continue;
                    }
                    return None;
                }
            }
        }
    }

    /// Interactive read with prompt + line editing + history. Falls back to
    /// a plain read when stdin is not a terminal-editable stream.
    pub fn read_line_interactive(&mut self, prompt: &str) -> Option<String> {
        // If the top of stack is a file (\i from interactive), read plainly.
        if self.sources.len() > 1 {
            return self.read_line_raw();
        }
        match read_line_edited(prompt, &mut self.history) {
            Some(EditResult::Line(l)) => {
                if !l.trim().is_empty() {
                    self.history.push(l.clone());
                }
                Some(l)
            }
            Some(EditResult::Interrupt) => Some(String::new()),
            None => None,
        }
    }
}

pub(crate) fn io_errmsg(e: &std::io::Error) -> String {
    // strerror-style text, matching what psql shows ("No such file or
    // directory").
    #[cfg(unix)]
    {
        if let Some(code) = e.raw_os_error() {
            unsafe {
                let p = libc::strerror(code);
                if !p.is_null() {
                    return std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned();
                }
            }
        }
    }
    e.to_string()
}

enum EditResult {
    Line(String),
    Interrupt,
}

#[cfg(unix)]
fn read_stdin_fd(fd: i32, buf: &mut [u8]) -> isize {
    // SAFETY: buf is a valid writable slice; fd is the stdin descriptor.
    unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) }
}

#[cfg(unix)]
#[allow(clippy::ptr_arg)]
fn read_line_edited(prompt: &str, history: &mut Vec<String>) -> Option<EditResult> {
    use std::os::fd::AsRawFd;
    let stdin_fd = std::io::stdin().as_raw_fd();
    // Raw mode.
    // SAFETY: zeroed termios and tcgetattr on the valid stdin fd.
    let (orig, term_rc) = unsafe {
        let mut o: libc::termios = std::mem::zeroed();
        let rc = libc::tcgetattr(stdin_fd, &mut o);
        (o, rc)
    };
    if term_rc != 0 {
        // Not a tty after all: plain read.
        print!("{prompt}");
        let _ = std::io::stdout().flush();
        let mut s = String::new();
        return match std::io::stdin().read_line(&mut s) {
            Ok(0) | Err(_) => None,
            Ok(_) => {
                while s.ends_with('\n') || s.ends_with('\r') {
                    s.pop();
                }
                Some(EditResult::Line(s))
            }
        };
    }
    let mut raw = orig;
    raw.c_lflag &= !(libc::ECHO | libc::ICANON | libc::ISIG);
    raw.c_iflag &= !(libc::IXON | libc::ICRNL);
    unsafe { libc::tcsetattr(stdin_fd, libc::TCSANOW, &raw) };

    let restore = |orig: &libc::termios| unsafe {
        libc::tcsetattr(stdin_fd, libc::TCSANOW, orig);
    };

    let mut buf: Vec<char> = Vec::new();
    let mut pos = 0usize;
    let mut hist_idx = history.len();
    let mut saved_line: Option<Vec<char>> = None;
    let mut out = std::io::stdout();
    let redraw = |out: &mut std::io::Stdout, buf: &[char], pos: usize| {
        let line: String = buf.iter().collect();
        let _ = write!(out, "\r\x1b[K{prompt}{line}");
        let back = buf.len() - pos;
        if back > 0 {
            let _ = write!(out, "\x1b[{back}D");
        }
        let _ = out.flush();
    };
    let _ = write!(out, "{prompt}");
    let _ = out.flush();

    let mut byte = [0u8; 1];
    let mut pending: Vec<u8> = Vec::new();
    loop {
        let n = read_stdin_fd(stdin_fd, &mut byte);
        if n <= 0 {
            restore(&orig);
            let _ = writeln!(out);
            return if buf.is_empty() {
                None
            } else {
                Some(EditResult::Line(buf.iter().collect()))
            };
        }
        let b = byte[0];
        match b {
            b'\r' | b'\n' => {
                restore(&orig);
                let _ = writeln!(out);
                let _ = out.flush();
                return Some(EditResult::Line(buf.iter().collect()));
            }
            0x03 => {
                // Ctrl-C: abandon the line.
                restore(&orig);
                let _ = writeln!(out, "^C");
                let _ = out.flush();
                return Some(EditResult::Interrupt);
            }
            0x04 => {
                // Ctrl-D on empty line = EOF.
                if buf.is_empty() {
                    restore(&orig);
                    let _ = writeln!(out);
                    return None;
                }
            }
            0x7f | 0x08 => {
                if pos > 0 {
                    buf.remove(pos - 1);
                    pos -= 1;
                    redraw(&mut out, &buf, pos);
                }
            }
            0x01 => {
                pos = 0;
                redraw(&mut out, &buf, pos);
            }
            0x05 => {
                pos = buf.len();
                redraw(&mut out, &buf, pos);
            }
            0x0b => {
                buf.truncate(pos);
                redraw(&mut out, &buf, pos);
            }
            0x15 => {
                buf.drain(..pos);
                pos = 0;
                redraw(&mut out, &buf, pos);
            }
            0x1b => {
                // Escape sequence: read [ + final byte.
                let mut b2 = [0u8; 1];
                if read_stdin_fd(stdin_fd, &mut b2) <= 0 {
                    continue;
                }
                if b2[0] != b'[' {
                    continue;
                }
                let mut b3 = [0u8; 1];
                if read_stdin_fd(stdin_fd, &mut b3) <= 0 {
                    continue;
                }
                match b3[0] {
                    b'A' => {
                        // Up: previous history entry.
                        if hist_idx > 0 {
                            if hist_idx == history.len() {
                                saved_line = Some(buf.clone());
                            }
                            hist_idx -= 1;
                            buf = history[hist_idx].chars().collect();
                            pos = buf.len();
                            redraw(&mut out, &buf, pos);
                        }
                    }
                    b'B' => {
                        if hist_idx < history.len() {
                            hist_idx += 1;
                            buf = if hist_idx == history.len() {
                                saved_line.take().unwrap_or_default()
                            } else {
                                history[hist_idx].chars().collect()
                            };
                            pos = buf.len();
                            redraw(&mut out, &buf, pos);
                        }
                    }
                    b'C' => {
                        if pos < buf.len() {
                            pos += 1;
                            redraw(&mut out, &buf, pos);
                        }
                    }
                    b'D' => {
                        if pos > 0 {
                            pos -= 1;
                            redraw(&mut out, &buf, pos);
                        }
                    }
                    b'3' => {
                        // Delete key: consume '~'.
                        let mut b4 = [0u8; 1];
                        let _ = read_stdin_fd(stdin_fd, &mut b4);
                        if pos < buf.len() {
                            buf.remove(pos);
                            redraw(&mut out, &buf, pos);
                        }
                    }
                    b'H' => {
                        pos = 0;
                        redraw(&mut out, &buf, pos);
                    }
                    b'F' => {
                        pos = buf.len();
                        redraw(&mut out, &buf, pos);
                    }
                    _ => {}
                }
            }
            _ => {
                // Assemble UTF-8 sequences.
                pending.push(b);
                if let Ok(s) = std::str::from_utf8(&pending) {
                    if let Some(c) = s.chars().next() {
                        buf.insert(pos, c);
                        pos += 1;
                        pending.clear();
                        redraw(&mut out, &buf, pos);
                    }
                } else if pending.len() >= 4 {
                    pending.clear();
                }
            }
        }
    }
}

#[cfg(not(unix))]
fn read_line_edited(prompt: &str, _history: &mut Vec<String>) -> Option<EditResult> {
    print!("{prompt}");
    let _ = std::io::stdout().flush();
    let mut s = String::new();
    match std::io::stdin().read_line(&mut s) {
        Ok(0) | Err(_) => None,
        Ok(_) => {
            while s.ends_with('\n') || s.ends_with('\r') {
                s.pop();
            }
            Some(EditResult::Line(s))
        }
    }
}

// Keep Read imported on non-unix builds.
#[allow(unused)]
fn _read_marker<R: Read>(_r: R) {}

#[cfg(test)]
mod tests {
    use super::InputStack;

    // command.c:4934 canonicalize_path_enc runs before fopen for -f and \i:
    // ".." resolves lexically and the message names the canonical path.
    #[test]
    fn script_paths_are_canonicalized_before_open() {
        let raw = "no_such_dir_b181/../b181_missing.sql";
        let err = InputStack::files(&[raw.to_string()])
            .err()
            .expect("open fails");
        assert!(err.starts_with("b181_missing.sql: "), "{err}");
        let mut st = InputStack::stdin();
        let err = st.push_file(raw).unwrap_err();
        assert!(err.starts_with("b181_missing.sql: "), "{err}");
    }
}
