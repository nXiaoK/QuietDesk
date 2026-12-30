//! Shared validation for address-book changes. The native host supplies
//! both the current revision and group choices, never the web client.
use quietdesk_workspace_protocol::rpc::{BookChange, BookEdit, BookRecord, Failure};
use serde_json::{Value, json};

pub fn mutation(
    live: &BookRecord,
    input: BookChange,
    en: bool,
) -> Result<(Value, &'static str), Failure> {
    let t = |zh: &'static str, english: &'static str| if en { english } else { zh };
    let group = live.is_group;
    if live.key != input.key || live.busy {
        return Err("stale".into());
    }
    let mut value = Value::Null;
    let resolve = match input.edit {
        BookEdit::Save if !live.draft => {
            let edit = input.value.ok_or("stale")?;
            let name = edit.name.trim();
            if name.chars().count() > 64
                || name.contains(char::is_control)
                || group && name.is_empty()
            {
                return Err(Failure::field(
                    "name",
                    t(
                        "请检查名称，最多 64 个字符。",
                        "Check the name, up to 64 characters.",
                    ),
                ));
            }
            if group {
                value = json!({"name":name});
            } else {
                if !edit.group.is_empty() && !live.groups.iter().any(|entry| entry.id == edit.group)
                {
                    return Err(Failure::field(
                        "group",
                        t("请重新选择分组。", "Select a current group."),
                    ));
                }
                let tags: Vec<_> = edit
                    .tags
                    .iter()
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
                    .collect();
                if tags.len() > 16
                    || tags.iter().collect::<std::collections::HashSet<_>>().len() != tags.len()
                    || tags
                        .iter()
                        .any(|s| s.chars().count() > 64 || s.contains(char::is_control))
                {
                    return Err(Failure::field(
                        "tags",
                        t(
                            "最多 16 个不同标签，每个最多 64 个字符。",
                            "Use up to 16 unique tags of up to 64 characters.",
                        ),
                    ));
                }
                value = json!({"alias":name,"groupID":edit.group,"tags":tags,"pinned":edit.pinned});
            }
            ""
        }
        BookEdit::Remove if live.exists && !live.draft => "",
        BookEdit::Merge if live.conflict => "merge",
        BookEdit::Discard if live.draft => "discard",
        BookEdit::Overwrite if live.conflict => "overwrite",
        _ => return Err("stale".into()),
    };

    Ok((value, resolve))
}
