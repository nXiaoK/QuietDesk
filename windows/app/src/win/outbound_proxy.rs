use super::settings;
use quietdesk_core::outbound_proxy::{self, Profile, Scope};
use serde_json::{Map, Value};
pub(super) fn install(settings: &settings::Settings) {
    let profiles: Map<_, _> = settings
        .outbound_proxies
        .iter()
        .map(|(scope, sealed)| {
            let profile = settings::unprotect(sealed).and_then(|value| serde_json::from_str(&value).ok()).unwrap_or(Value::Null);
            (scope.clone(), profile)
        })
        .collect();
    outbound_proxy::configure(&Value::Object(profiles));
}

/// Return non-secret display fields only. Never echo credentials to the WebView.
pub(super) fn fields(settings: &settings::Settings, scope: Scope) -> Option<(String, String, String, bool)> {
    let sealed = settings.outbound_proxies.get(scope.id())?;
    let value: Value = serde_json::from_str(&settings::unprotect(sealed)?).ok()?;
    Some((
        value["protocol"].as_str()?.into(),
        value["host"].as_str()?.into(),
        value["port"].as_u64()?.to_string(),
        value["username"].as_str().is_some_and(|s| !s.is_empty()),
    ))
}

pub(super) fn save(settings: &mut settings::Settings, scope: Scope, value: Option<Value>) -> Result<(), String> {
    let scope = scope.id().to_owned();
    let value = if let Some(value) = value {
        let profile = Profile::parse(value).map_err(|error| error.to_string())?;
        let plaintext = serde_json::to_string(&profile).map_err(|_| "无法保存代理配置")?;
        Some(settings::protect(&plaintext).map_err(|_| "无法用 Windows DPAPI 保护代理配置")?)
    } else {
        None
    };
    let mut updated = settings.clone();
    if let Some(value) = value {
        updated.outbound_proxies.insert(scope, value);
    } else {
        updated.outbound_proxies.remove(&scope);
    }
    updated.save().map_err(|error| error.to_string())?;
    *settings = updated;
    Ok(())
}
