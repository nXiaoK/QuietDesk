use super::*;
use crate::win::tool_route::Paired;
use rpc::LaunchMode;

impl Panels {
    pub(in crate::win::ui::desktop) fn paired_file_record(main: &Main, record: &Connection) -> bool {
        if record.id_trust.is_some() || !matches!(parse_account_address(&record.address), Ok(None)) {
            return false;
        }
        if let Some(node) = record.synced_relay.as_ref() {
            return main.relay_available(node);
        }
        validate_direct_endpoint(&record.address, record.port).is_ok()
    }

    pub(super) fn capture_file_targets(&mut self, main: &Main) {
        self.file_records = main
            .settings
            .connections
            .iter()
            .enumerate()
            .filter(|(_, record)| Self::paired_file_record(main, record))
            .map(|(i, record)| (Uuid::new_v4().to_string(), i, record.clone()))
            .collect();
    }

    pub(super) fn file_view(&mut self, main: &Main) -> rpc::FileCenter {
        let mut view = self.files.view(main.account.get(), &main.file_grants);
        if view.session.is_none() {
            view.targets.extend(
                self.file_records
                    .iter()
                    .filter(|(_, index, record)| main.settings.connections.get(*index) == Some(record) && Self::paired_file_record(main, record))
                    .map(|(id, _, record)| rpc::FileRecord {
                        id: id.clone(),
                        name: record.display_name().into(),
                        detail: record.endpoint_label(),
                        steps: vec![rpc::FileTargetStep::Browse],
                    }),
            );
        }
        view
    }

    pub(super) fn file_action(&mut self, main: &mut Main, operation: Operation) -> Result<(), Failure> {
        if let Operation::FileTarget(ref value) = operation
            && value.step == rpc::FileTargetStep::Browse
            && let Some((_, index, record)) = self.file_records.iter().find(|(key, _, _)| key == &value.id).cloned()
        {
            return self.open_paired_record(main, index, &record, "", LaunchMode::Files);
        }
        self.files.perform(main.window, &main.runtime, main.account.get(), &mut main.file_grants, operation)
    }

    pub(in crate::win::ui::desktop) fn open_paired_record(
        &mut self,
        main: &Main,
        index: usize,
        record: &Connection,
        entered: &str,
        mode: LaunchMode,
    ) -> Result<(), Failure> {
        if main.settings.connections.get(index) != Some(record) || !Self::paired_file_record(main, record) {
            return Err("stale".into());
        }
        let key = if entered.is_empty() {
            record.pairing_key()
        } else {
            Some(PairingKey::parse(entered).map_err(|_| Failure::field("secret", t("请检查配对码。", "Check the pairing code.")))?)
        };
        let Some(key) = key else {
            if self.page == Some(Page::Devices) {
                return Err(Failure::field("secret", t("请重新填写配对码。", "Enter the pairing code again.")));
            }
            self.inspect_saved(main, index, record.clone());
            self.message = Some(t("请填写配对码后选择文件。", "Enter the pairing code, then choose Files.").into());
            return Ok(());
        };
        let endpoint = if let Some(reference) = record.synced_relay.clone() {
            Paired::owned(main.account.clone(), main.account_relay_state().ok_or("stale")?.0, reference, key)
        } else {
            Paired::direct(record.address.clone(), record.port, key)
        }
        .map_err(|_| "stale")?;
        self.open_paired_tool(main, record.display_name().into(), endpoint, mode)
    }

    pub(super) fn open_paired_tool(&mut self, main: &Main, name: String, endpoint: Paired, mode: LaunchMode) -> Result<(), Failure> {
        match mode {
            LaunchMode::Files => {
                self.open(main, Page::Files);
                self.files.paired(&main.runtime, name, endpoint)
            }
            LaunchMode::Mapping => {
                self.open(main, Page::Mappings);
                self.mappings.paired(name, endpoint);
                Ok(())
            }
            LaunchMode::Desktop => Err("stale".into()),
        }
    }
}
