use super::*;
use crate::win::{crash_report, diagnostic_export};
use rpc::DiagnosticStep;

impl Panels {
    pub(super) fn diagnostics(&self) -> rpc::DiagnosticState {
        rpc::DiagnosticState {
            reports: vec![],
            addresses: None,
            preview: self.report.clone(),
            detail: None,
            saving: false,
            incident: Some(crash_report::summary()),
            clearable: crash_report::recent().is_some(),
            boot_reports: crate::unattended_install::unattended_enabled(),
            error: None,
        }
    }

    pub(super) fn change_diagnostics(&mut self, main: &Main, operation: Operation) -> Result<(), Failure> {
        let Operation::Diagnostic(input) = operation else {
            return Err("stale".into());
        };
        if input.id.is_some() {
            return Err("stale".into());
        }
        match input.step {
            DiagnosticStep::Preview if self.report.is_none() => self.preview()?,
            DiagnosticStep::Refresh if self.report.is_some() => self.preview()?,
            DiagnosticStep::List => {
                self.report = None;
                self.token = Uuid::new_v4().to_string();
            }
            DiagnosticStep::ClearIncident if self.report.is_none() && crash_report::recent().is_some() => {
                crash_report::clear();
                self.token = Uuid::new_v4().to_string();
            }
            DiagnosticStep::ExportJson => match diagnostic_export::export(main.window, self.report.as_deref().ok_or("stale")?) {
                Ok(true) => self.message = Some(t("报告已保存。", "Report saved.").into()),
                Ok(false) => {}
                Err(problem) => return Err(Failure::reason(problem)),
            },
            DiagnosticStep::BootReports if self.report.is_none() && crate::unattended_install::unattended_enabled() => {
                let Some(_consent) = main.host_activity.begin_account_consent() else {
                    return Err(Failure::reason(L::telemetry_busy.text()));
                };
                if DesktopLease::acquire().initial_status().is_err() {
                    return Err(Failure::reason(L::telemetry_local.text()));
                }
                if !crate::win::unattended::review_reports(main.window) {
                    return Err(Failure::reason(L::boot_reports_failed.text()));
                }
            }
            _ => return Err("stale".into()),
        }
        Ok(())
    }

    fn preview(&mut self) -> Result<(), Failure> {
        self.report = Some(diagnostic_export::preview().map_err(|_| Failure::reason(t("无法生成诊断报告。", "Could not generate the report.")))?);
        self.token = Uuid::new_v4().to_string();
        Ok(())
    }
}

#[test]
fn diagnostics_exports_only_the_frozen_preview() {
    let mut panels = Panels::default();
    assert!(panels.diagnostics().preview.is_none());
    assert!(panels.preview().is_ok());
    let preview = panels.diagnostics().preview.unwrap();
    let token = panels.token.clone();
    assert_eq!(panels.report.as_deref(), Some(preview.as_str()));
    assert!(panels.preview().is_ok());
    assert_ne!(panels.token, token);
    panels.dismiss();
    assert!(panels.report.is_none());
}
