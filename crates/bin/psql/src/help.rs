//! \? and \h output: psql 18's slashUsage() and helpSQL() text, captured
//! verbatim from PostgreSQL 18 psql (slash_usage.txt / help_topics.txt /
//! sql_help.txt).

const SLASH_USAGE_RAW: &str = include_str!("slash_usage.txt");
const HELP_TOPICS_RAW: &str = include_str!("help_topics.txt");
const SQL_HELP_RAW: &str = include_str!("sql_help.txt");

/// The \c line embeds the current database name (slashUsage's currdb arm).
/// The capture was taken while connected to "postgres"; substitute the live
/// database at print time.
pub fn slash_usage(current_db: Option<&str>) -> String {
    let needle = "connect to new database (currently \"postgres\")";
    let replacement = match current_db {
        Some(db) => format!("connect to new database (currently \"{db}\")"),
        None => "connect to new database (currently no connection)".to_string(),
    };
    SLASH_USAGE_RAW.replacen(needle, &replacement, 1)
}

/// helpSQL(topic, pager) text. `topic` is empty for no argument (the
/// "Available help:" listing); otherwise prefix matching follows C's three
/// passes: exact/whole input, first two words, then first word.
pub fn help_sql(topic: &str) -> String {
    if topic.is_empty() {
        // The final available-help row has only its padded first column;
        // store it without trailing spaces and restore C's %-*s padding.
        return HELP_TOPICS_RAW.replace(
            "  CREATE USER\n",
            &format!("  CREATE USER{}\n", " ".repeat(22)),
        );
    }
    // Split the captured `\h *` output into its per-command blocks. Each
    // block starts with "Command:     " and ends where the next one starts
    // (including the blank line before the next "Command:").
    let blocks: Vec<(&str, &str)> = {
        let mut starts: Vec<usize> = Vec::new();
        let mut off = 0usize;
        for line in SQL_HELP_RAW.split_inclusive('\n') {
            if line.starts_with("Command:     ") {
                starts.push(off);
            }
            off += line.len();
        }
        let mut v = Vec::with_capacity(starts.len());
        for (i, &start) in starts.iter().enumerate() {
            let end = starts.get(i + 1).copied().unwrap_or(SQL_HELP_RAW.len());
            let block = &SQL_HELP_RAW[start..end];
            let rest = &block["Command:     ".len()..];
            let cmd = rest.split('\n').next().unwrap_or("");
            v.push((cmd, block));
        }
        v
    };

    let bytes = topic.as_bytes();
    let mut len = bytes.len();
    for pass in 1..=3 {
        if pass > 1 {
            let mut wordlen = 1usize;
            let mut j = 1usize;
            while j < len {
                let c = bytes.get(j).copied().unwrap_or(0);
                j += 1;
                if c == b' ' {
                    break;
                }
                wordlen += 1;
            }
            if pass == 2 && j < len {
                wordlen += 1;
                while j < len {
                    let c = bytes.get(j).copied().unwrap_or(0);
                    j += 1;
                    if c == b' ' {
                        break;
                    }
                    wordlen += 1;
                }
            }
            if wordlen >= len {
                continue;
            }
            len = wordlen;
        }
        let mut out = String::new();
        for (cmd, block) in &blocks {
            let matches = if topic == "*" {
                true
            } else {
                let cb = cmd.as_bytes();
                cb.len() >= len && cb[..len].eq_ignore_ascii_case(&bytes[..len])
            };
            if matches {
                out.push_str(block);
                // The on-disk corpus omits the final blank line at EOF;
                // every C helpSQL block ends with one blank line.
                if !block.ends_with("\n\n") {
                    out.push('\n');
                }
                if topic.eq_ignore_ascii_case(cmd) {
                    break;
                }
            }
        }
        if !out.is_empty() {
            return out;
        }
    }
    format!(
        "No help available for \"{topic}\".\nTry \\h with no arguments to see available help.\n"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sql_help_topic_prefix_and_fallbacks() {
        let sel = help_sql("select");
        assert!(sel.starts_with("Command:     SELECT\n"), "{sel}");
        assert!(sel.ends_with("URL: https://www.postgresql.org/docs/18/sql-select.html\n\n"));
        // Extra trailing words fall back to the opening keyword like C, so
        // both SELECT and SELECT INTO match the six-char prefix.
        let extra = help_sql("select extra");
        assert!(extra.starts_with(&sel), "{extra}");
        assert!(extra.contains("Command:     SELECT INTO\n"), "{extra}");
        // Case-insensitive exact match stops at one block.
        assert_eq!(help_sql("COPY"), help_sql("copy"));
        assert!(help_sql("copy").starts_with("Command:     COPY\n"));
        // Case-insensitive prefix match can yield multiple blocks.
        let multi = help_sql("create ta");
        assert!(multi.contains("Command:     CREATE TABLE\n"));
        // Star lists everything; no match keeps C's two-line message.
        assert_eq!(help_sql("*").matches("Command:     ").count(), 185);
        assert_eq!(
            help_sql("bogusxyz"),
            "No help available for \"bogusxyz\".\nTry \\h with no arguments to see available help.\n"
        );
        // No-arg listing is the captured 80-column available-help table.
        assert!(help_sql("").starts_with("Available help:\n"));
    }
}
