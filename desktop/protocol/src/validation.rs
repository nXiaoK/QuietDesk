use crate::rpc::{Failure, Operation};

impl From<&str> for Failure {
    fn from(code: &str) -> Self {
        Self {
            code: code.into(),
            field: None,
            message: None,
        }
    }
}

impl Failure {
    pub fn field(field: &str, message: impl Into<String>) -> Self {
        Self {
            code: "invalid".into(),
            field: Some(field.into()),
            message: Some(message.into()),
        }
    }

    pub fn reason(message: impl Into<String>) -> Self {
        Self {
            code: "failed".into(),
            field: None,
            message: Some(message.into()),
        }
    }
}

/// Check the outer capability and per-value bounds here. Native handlers still
/// validate target ownership, live availability, ranges and cross-field rules.
pub fn command(scope: &str, operation: &Operation) -> bool {
    fn bounded(value: &serde_json::Value) -> bool {
        match value {
            serde_json::Value::String(s) => s.len() <= 6144 && !s.contains('\0'),
            serde_json::Value::Array(list) => list.len() <= 512 && list.iter().all(bounded),
            serde_json::Value::Object(fields) => fields.values().all(bounded),
            _ => true,
        }
    }
    if let Operation::ReadDirectory(query) = operation
        && (query.offset >= crate::files::DIRECTORY_LIMIT || query.directory.len() != 36)
    {
        return false;
    }
    if let Operation::Dial(input) | Operation::TestPairing(input) = operation {
        use crate::rpc::{DialKind, PathChoice};
        if input.port == 0
            || input.target.len() > 512
            || input.secret.len() > 512
            || input.target.contains(char::is_control)
            || input.secret.contains(char::is_control)
            || (input.target.trim().is_empty() && input.path == PathChoice::Direct)
            || (input.kind == DialKind::Address && input.target.contains("://"))
        {
            return false;
        }
    }
    scope.len() == 36
        && scope.bytes().enumerate().all(|(i, c)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
        && serde_json::to_value(operation).is_ok_and(|value| bounded(&value))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Action;

    #[test]
    fn only_typed_commands_are_allowed_and_the_renderer_cannot_supply_paths_or_display_fields() {
        for action in [
            r#"{"kind":"submit","token":"id","command":"save","values":{}}"#,
            r#"{"kind":"command","scope":"id","operation":{"kind":"wallAction","data":{"step":"add","id":"device","image":"forged"}}}"#,
            r#"{"kind":"command","scope":"id","operation":{"kind":"transferItems","data":{"directory":"a","destination":"b","side":"local","selection":"1","path":"/outside"}}}"#,
            r#"{"kind":"command","scope":"id","operation":{"kind":"wallAction","data":{"step":"unknown"}}}"#,
        ] {
            assert!(serde_json::from_str::<Action>(action).is_err());
        }
    }

    #[test]
    fn static_command_contract_rejects_spoofed_fields_and_unbounded_values() {
        let request = |op: &str| {
            let data = format!(
                r#"{{"kind":"command","scope":"10101010-0000-4444-bbbb-123456789abc","operation":{op}}}"#
            );
            serde_json::from_str::<Action>(&data).is_ok_and(|a| a.valid())
        };
        assert!(request(
            r#"{"kind":"assignShortcut","data":{"id":"one","chord":{"ctrl":true,"alt":false,"shift":false,"meta":false,"key":10}}}"#
        ));
        for op in [
            r#"{"kind":"assignShortcut","data":{"id":"one","unknown":true}}"#,
            r#"{"kind":"assignShortcut","data":{"id":"one","chord":{"key":"12"}}}"#,
            r#"{"kind":"addException","data":{"key":-1,"alt":true,"ctrl":true,"shift":false,"meta":false}}"#,
            r#"{"kind":"updateApp","data":{"target":"one","step":"runShell"}}"#,
            r#"{"kind":"setLanguage","data":{"id":"en\u0000"}}"#,
            r#"{"kind":"unrecognized"}"#,
        ] {
            assert!(!request(op));
        }
        let failure = Failure::field("chord", "reserved");
        assert_eq!(serde_json::to_value(failure).unwrap()["field"], "chord");
    }
}
