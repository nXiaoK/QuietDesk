use super::*;
use crate::win::share_password::scope;

impl Main {
    pub(super) fn save_share_password(
        &mut self,
        member: &Membership,
        state: &Snapshot,
        desktop: &DesktopLease,
        next: Option<String>,
    ) -> Result<(), &'static str> {
        let owner = scope(member);
        if desktop.check().is_err()
            || !self.account.get().and_then(|a| a.current_snapshot()).is_some_and(|s| {
                s.membership().as_ref() == Some(member)
                    && s.directory_epoch == state.directory_epoch
                    && s.helper_generation == state.helper_generation
                    && s.settings.account_direct == state.settings.account_direct
                    && s.settings.confirm_account_direct == state.settings.confirm_account_direct
            })
        {
            return Err("stale");
        }
        let previous = self.settings.share_passwords.clone();
        match next {
            Some(value) => {
                self.settings.share_passwords.insert(owner, value);
            }
            None => {
                self.settings.share_passwords.remove(&owner);
            }
        }
        if self.settings.save().is_err() {
            self.settings.share_passwords = previous;
            return Err("failed");
        }
        self.account.share_passwords().replace(&self.settings.share_passwords);
        Ok(())
    }
}
