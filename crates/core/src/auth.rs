//! Credentials shared by every network protocol (server spec "Server
//! password", flight-sql design D3): the single user `scratchdb`, generated
//! passwords and password checks.

use std::io;

/// The only user until users and permissions exist (step 4).
pub const USER: &str = "scratchdb";

/// Length of a generated password.
pub const PASSWORD_LENGTH: usize = 24;

/// A random password of [`PASSWORD_LENGTH`] characters from `[A-Za-z0-9]`,
/// drawn from the operating system's random source.
pub fn generate_password() -> io::Result<String> {
    const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    // 62 * 4 = 248: bytes >= 248 are rejected so every character is equally likely.
    const LIMIT: u8 = 248;
    let mut password = String::with_capacity(PASSWORD_LENGTH);
    let mut buf = [0u8; 64];
    while password.len() < PASSWORD_LENGTH {
        getrandom::fill(&mut buf).map_err(io::Error::other)?;
        for byte in buf {
            if byte < LIMIT && password.len() < PASSWORD_LENGTH {
                password.push(char::from(ALPHABET[usize::from(byte % 62)]));
            }
        }
    }
    Ok(password)
}

/// Why a login was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthError {
    /// The user is not [`USER`]; the message names `scratchdb`.
    UnknownUser(String),
    /// The password does not match.
    WrongPassword,
}

impl std::fmt::Display for AuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnknownUser(user) => {
                write!(
                    f,
                    "user \"{user}\" does not exist; connect as user \"{USER}\""
                )
            }
            Self::WrongPassword => {
                write!(f, "password authentication failed for user \"{USER}\"")
            }
        }
    }
}

impl std::error::Error for AuthError {}

/// Check a clear-text login against the server password. The password
/// comparison takes the same time whatever the position of the first
/// difference.
pub fn check_password(user: &str, password: &str, expected: &str) -> Result<(), AuthError> {
    if user != USER {
        return Err(AuthError::UnknownUser(user.to_string()));
    }
    if constant_time_eq(password.as_bytes(), expected.as_bytes()) {
        Ok(())
    } else {
        Err(AuthError::WrongPassword)
    }
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    // The length is not secret (generated passwords have a fixed length).
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generated_password_has_length_and_alphabet() -> io::Result<()> {
        let pw = generate_password()?;
        assert_eq!(pw.len(), PASSWORD_LENGTH);
        assert!(pw.chars().all(|c| c.is_ascii_alphanumeric()));
        assert_ne!(pw, generate_password()?);
        Ok(())
    }

    #[test]
    fn accepts_the_right_password() {
        assert_eq!(check_password("scratchdb", "pw", "pw"), Ok(()));
    }

    #[test]
    fn rejects_a_wrong_password() {
        let err = check_password("scratchdb", "px", "pw");
        assert_eq!(err, Err(AuthError::WrongPassword));
        assert!(
            AuthError::WrongPassword
                .to_string()
                .contains("password authentication failed")
        );
        assert_eq!(
            check_password("scratchdb", "pw2", "pw"),
            Err(AuthError::WrongPassword)
        );
        assert_eq!(
            check_password("scratchdb", "", "pw"),
            Err(AuthError::WrongPassword)
        );
    }

    #[test]
    fn rejects_another_user_naming_scratchdb() {
        let err = check_password("postgres", "pw", "pw");
        assert_eq!(err, Err(AuthError::UnknownUser("postgres".into())));
        assert!(
            AuthError::UnknownUser("postgres".into())
                .to_string()
                .contains("scratchdb")
        );
    }
}
