use super::*;

impl Panels {
    pub(super) fn book_record(main: &Main, id: Uuid, group: bool, title: &str) -> rpc::BookRecord {
        let book = &main.directory;
        let kind = if group { "group" } else { "personal" };
        let value = book.value(kind, id);
        let draft = book.draft(kind, id);
        let conflict = draft["conflict"].is_object();
        let base = if conflict { &draft["conflict"] } else { book.entry(kind, id) };
        let version = base["version"].as_i64().unwrap_or_default();
        let name_key = if group { "name" } else { "alias" };
        let groups = if group { vec![] } else { book.group_choices().into_iter().map(|(id, name)| rpc::OptionName { id, name }).collect() };
        rpc::BookRecord {
            key: format!("{id}:{version}:{}:{conflict}", draft.is_object()),
            title: title.into(),
            is_group: group,
            draft: draft.is_object(),
            conflict,
            exists: value.is_object(),
            busy: book.busy(),
            issue: None,
            value: rpc::BookValue {
                name: value[name_key].as_str().unwrap_or_default().into(),
                group: value["groupID"].as_str().unwrap_or_default().into(),
                tags: value["tags"].as_array().into_iter().flatten().filter_map(|v| v.as_str().map(str::to_string)).collect(),
                pinned: value["pinned"] == true,
            },
            groups,
        }
    }

    pub(super) fn change_book(&self, main: &mut Main, id: Uuid, group: bool, input: rpc::BookChange) -> Result<(), Failure> {
        let account = main.account.get().ok_or("stale")?;
        let current = account.current_snapshot().ok_or("stale")?;
        if !main.directory.available() || self.owner.is_none() || self.owner != current.membership() {
            return Err("stale".into());
        }
        let live = Self::book_record(main, id, group, "");
        let (value, resolve) = quietdesk_desktop_native::book::mutation(&live, input, crate::win::localization::english())?;
        main.directory.edit_from_workspace(&account, if group { "group" } else { "personal" }, id, value, resolve).map_err(Into::into)
    }
}
