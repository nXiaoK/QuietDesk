//! A directory is read in bounded blocks, separate from progress updates.
//! Indexes refer to an immutable native listing for a single generation.
//! No renderer-provided local or remote source path is used.
use crate::rpc::{Failure, FileBlock, FileRead, FileRow};

pub const DIRECTORY_LIMIT: usize = 10_000;
pub const BLOCK_LIMIT: usize = 512;
pub const TASK_PAGE: usize = 32;
pub const HISTORY_PAGE: usize = 32;

pub fn block(
    query: &FileRead,
    generation: &str,
    count: usize,
    mut row: impl FnMut(usize) -> FileRow,
) -> Result<FileBlock, Failure> {
    if query.directory != generation || count > DIRECTORY_LIMIT || query.offset >= count {
        return Err("stale".into());
    }
    let mut remaining = 512 * 1024;
    let mut rows = Vec::new();
    for index in query.offset..count.min(query.offset + BLOCK_LIMIT) {
        let item = row(index);
        let bytes = item.name.len() + item.label.len() + item.size.len();
        if bytes > remaining {
            break;
        }
        remaining -= bytes;
        rows.push(item);
    }
    if rows.is_empty() {
        return Err("invalid".into());
    }
    Ok(FileBlock {
        directory: generation.into(),
        offset: query.offset,
        rows,
    })
}

// Four consecutive display indexes per digit, low bit first. Even a full
// 10,000-item selection fits in one request. Reject trailing and empty bits.
pub fn selected(mask: &str, count: usize) -> Result<Vec<usize>, Failure> {
    if count > DIRECTORY_LIMIT || mask.len() != count.div_ceil(4) {
        return Err("stale".into());
    }
    let mut indexes = Vec::new();
    for (n, digit) in mask.bytes().enumerate() {
        let value = match digit {
            b'0'..=b'9' => digit - b'0',
            b'a'..=b'f' => digit - b'a' + 10,
            _ => return Err("invalid".into()),
        };
        for bit in 0..4 {
            if value & (1 << bit) != 0 {
                let index = n * 4 + bit;
                if index >= count {
                    return Err("stale".into());
                }
                indexes.push(index);
            }
        }
    }
    if indexes.is_empty() {
        return Err("invalid".into());
    }
    Ok(indexes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rpc::{FileItemType, FileSide};

    #[test]
    fn all_displayed_items_fit_in_one_typed_request() {
        let mask = "f".repeat(2500);
        assert!(selected(&mask, 10_000).is_ok_and(|rows| rows == (0..10_000).collect::<Vec<_>>()));
        assert!(selected("52", 6).is_ok_and(|rows| rows == [0, 2, 5]));
        for bad in ["", "0", "00", "000", "ff", "g0", "5#", "1A", "58"] {
            assert!(selected(bad, 6).is_err());
        }
        let id = "5128a5eb-a0ae-4ce0-9470-48f67335f251";
        let action = crate::Action::Command {
            scope: id.into(),
            operation: crate::rpc::Operation::TransferItems(crate::rpc::FileSelection {
                side: FileSide::Local,
                directory: id.into(),
                destination: id.into(),
                selection: mask,
            }),
        };
        assert!(action.valid());
        assert!(crate::encode(&action, crate::MAX_REQUEST).is_ok());
    }

    #[test]
    fn block_reads_stop_at_the_row_and_byte_limits_and_reject_stale_ids() {
        let row = |i: usize| FileRow {
            name: i.to_string(),
            r#type: FileItemType::File,
            label: String::new(),
            size: u64::MAX.to_string(),
            modified: None,
            transferable: true,
        };
        let mut query = FileRead {
            side: FileSide::Remote,
            directory: "new".into(),
            offset: 0,
        };
        assert!(block(&query, "old", 600, row).is_err());
        assert!(block(&query, "new", 600, row).is_ok_and(|r| r.rows.len() == 512));
        assert!(
            block(&query, "new", 600, |i| FileRow {
                label: "x".repeat(4096),
                ..row(i)
            })
            .is_ok_and(|r| r.rows.len() < 128)
        );
        query.offset = 512;
        assert!(
            block(&query, "new", 600, row)
                .is_ok_and(|r| r.rows.len() == 88 && r.rows[0].name == "512")
        );
        query.offset = usize::MAX;
        assert!(block(&query, "new", 600, row).is_err());
    }
}
