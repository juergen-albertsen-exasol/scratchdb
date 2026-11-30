//! Postgres client settings `application_name` and `extra_float_digits`
//! (sql-admin spec "Postgres client settings", pg-wire design D13): session
//! settings that Postgres drivers set when they connect.

use std::sync::{Mutex, PoisonError};

use crate::error::{Error, ErrorCategory, Result};

pub(crate) const APPLICATION_NAME: &str = "application_name";
pub(crate) const EXTRA_FLOAT_DIGITS: &str = "extra_float_digits";

/// The setting names, as `SHOW ALL` lists them.
pub(crate) const NAMES: [&str; 2] = [APPLICATION_NAME, EXTRA_FLOAT_DIGITS];

#[derive(Debug, Clone, PartialEq, Eq)]
struct Values {
    application_name: String,
    extra_float_digits: i32,
}

impl Default for Values {
    fn default() -> Self {
        Self {
            application_name: String::new(),
            extra_float_digits: 1,
        }
    }
}

/// The client settings of one session.
#[derive(Debug, Default)]
pub(crate) struct ClientSettings {
    values: Mutex<Values>,
}

/// The canonical name if `name` is a client setting.
pub(crate) fn canonical(name: &str) -> Option<&'static str> {
    NAMES.into_iter().find(|n| n.eq_ignore_ascii_case(name))
}

fn parse_extra_float_digits(value: &str) -> Result<i32> {
    value
        .trim()
        .parse::<i32>()
        .ok()
        .filter(|v| (-15..=3).contains(v))
        .ok_or_else(|| {
            Error::new(
                ErrorCategory::Type,
                format!(
                    "invalid value for {EXTRA_FLOAT_DIGITS}: {value} (an integer from -15 to 3)"
                ),
            )
        })
}

impl ClientSettings {
    /// Set `name` (a canonical name from [`canonical`]) to `value`; an
    /// invalid value leaves the setting unchanged.
    pub(crate) fn set(&self, name: &str, value: &str) -> Result<()> {
        let mut values = self.values.lock().unwrap_or_else(PoisonError::into_inner);
        match name {
            APPLICATION_NAME => values.application_name = value.to_string(),
            EXTRA_FLOAT_DIGITS => values.extra_float_digits = parse_extra_float_digits(value)?,
            other => {
                return Err(Error::new(
                    ErrorCategory::Internal,
                    format!("not a client setting: {other}"),
                ));
            }
        }
        Ok(())
    }

    /// The value of `name` as text.
    pub(crate) fn get(&self, name: &str) -> Option<String> {
        let values = self.values.lock().unwrap_or_else(PoisonError::into_inner);
        match name {
            APPLICATION_NAME => Some(values.application_name.clone()),
            EXTRA_FLOAT_DIGITS => Some(values.extra_float_digits.to_string()),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extra_float_digits_range() {
        let settings = ClientSettings::default();
        for ok in ["-15", "0", "3", " 2 "] {
            assert!(settings.set(EXTRA_FLOAT_DIGITS, ok).is_ok(), "{ok}");
        }
        for bad in ["4", "-16", "1.5", "abc", ""] {
            let err = settings.set(EXTRA_FLOAT_DIGITS, bad).err();
            assert_eq!(err.map(|e| e.category), Some(ErrorCategory::Type), "{bad}");
        }
        assert_eq!(settings.get(EXTRA_FLOAT_DIGITS).as_deref(), Some("2"));
    }
}
