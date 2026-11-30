//! `--listen <list>` (server spec "Listener selection", "Listen on localhost
//! only"; flight-sql design D2): every protocol starts on its default port
//! unless an entry moves it to another port or turns it `off`.

use std::net::Ipv4Addr;

/// A network protocol `scratchdb serve` can listen for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Protocol {
    /// The Postgres wire protocol.
    Pg,
    /// Arrow Flight SQL.
    Flight,
}

impl Protocol {
    const ALL: [Protocol; 2] = [Protocol::Pg, Protocol::Flight];

    pub fn name(self) -> &'static str {
        match self {
            Protocol::Pg => "pg",
            Protocol::Flight => "flight",
        }
    }

    pub fn default_port(self) -> u16 {
        match self {
            Protocol::Pg => 5433,
            Protocol::Flight => scratchdb_flight::DEFAULT_PORT,
        }
    }

    /// How the startup line names the protocol.
    pub fn label(self) -> &'static str {
        match self {
            Protocol::Pg => "Postgres wire protocol",
            Protocol::Flight => "Arrow Flight SQL",
        }
    }
}

/// One `--listen` entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Listener {
    pub protocol: Protocol,
    pub port: u16,
}

/// The listeners to start, in protocol order (`pg`, `flight`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Listeners(Vec<Listener>);

impl Default for Listeners {
    /// Every protocol on its default port.
    fn default() -> Self {
        Self(
            Protocol::ALL
                .iter()
                .map(|&protocol| Listener {
                    protocol,
                    port: protocol.default_port(),
                })
                .collect(),
        )
    }
}

impl Listeners {
    pub fn iter(&self) -> impl Iterator<Item = &Listener> {
        self.0.iter()
    }
}

/// Parse a `--listen` value: entries `name[=[host:]port]` or `name=off`,
/// separated by commas. Each entry changes only the protocol it names; the
/// others keep their default ports.
pub fn parse(value: &str) -> Result<Listeners, String> {
    let mut ports: Vec<(Protocol, Option<u16>)> = Protocol::ALL
        .iter()
        .map(|&p| (p, Some(p.default_port())))
        .collect();
    let mut seen: Vec<Protocol> = Vec::new();
    for entry in value.split(',') {
        let entry = entry.trim();
        if entry.is_empty() {
            return Err(
                "empty entry; expected name[=[127.0.0.1:]port] or name=off, e.g. pg=5433".into(),
            );
        }
        let (name, address) = match entry.split_once('=') {
            Some((name, address)) => (name.trim(), Some(address.trim())),
            None => (entry, None),
        };
        let protocol = Protocol::ALL
            .into_iter()
            .find(|p| p.name() == name)
            .ok_or_else(|| format!("unknown protocol '{name}'; expected pg or flight"))?;
        if seen.contains(&protocol) {
            return Err(format!("protocol '{name}' is given twice"));
        }
        seen.push(protocol);
        let port = match address {
            None => Some(protocol.default_port()),
            Some("off") => None,
            Some(address) => Some(port_of(entry, address)?),
        };
        for (p, slot) in &mut ports {
            if *p == protocol {
                *slot = port;
            }
        }
    }
    let listeners: Vec<Listener> = ports
        .into_iter()
        .filter_map(|(protocol, port)| port.map(|port| Listener { protocol, port }))
        .collect();
    if listeners.is_empty() {
        return Err("at least one protocol must be on".into());
    }
    Ok(Listeners(listeners))
}

/// The port of `[host:]port`; the host must be 127.0.0.1.
fn port_of(entry: &str, address: &str) -> Result<u16, String> {
    let port = match address.rsplit_once(':') {
        Some((host, port)) => {
            if host.parse::<Ipv4Addr>().ok() != Some(Ipv4Addr::LOCALHOST) {
                return Err(format!(
                    "'{entry}': scratchdb listens on 127.0.0.1 only (other addresses come with \
                     users and permissions)"
                ));
            }
            port
        }
        None => address,
    };
    port.parse::<u16>()
        .map_err(|_| format!("'{entry}': the port must be a number from 0 to 65535, or off"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn listeners(value: &str) -> Vec<(Protocol, u16)> {
        match parse(value) {
            Ok(l) => l.iter().map(|l| (l.protocol, l.port)).collect(),
            Err(e) => panic!("{value}: {e}"),
        }
    }

    #[track_caller]
    fn rejected(value: &str, fragments: &[&str]) {
        match parse(value) {
            Ok(l) => panic!("{value} accepted: {l:?}"),
            Err(e) => {
                for fragment in fragments {
                    assert!(e.contains(fragment), "{value}: {e}");
                }
            }
        }
    }

    #[test]
    fn default_is_both_protocols_on_their_ports() {
        let all: Vec<_> = Listeners::default()
            .iter()
            .map(|l| (l.protocol, l.port))
            .collect();
        assert_eq!(all, [(Protocol::Pg, 5433), (Protocol::Flight, 50051)]);
    }

    #[test]
    fn entries_change_only_their_protocol() {
        assert_eq!(
            listeners("pg=9999"),
            [(Protocol::Pg, 9999), (Protocol::Flight, 50051)]
        );
        assert_eq!(
            listeners("flight=0"),
            [(Protocol::Pg, 5433), (Protocol::Flight, 0)]
        );
        assert_eq!(
            listeners("flight=127.0.0.1:0"),
            [(Protocol::Pg, 5433), (Protocol::Flight, 0)]
        );
        assert_eq!(
            listeners(" pg = 1 , flight = 2 "),
            [(Protocol::Pg, 1), (Protocol::Flight, 2)]
        );
        // Order of entries does not matter.
        assert_eq!(
            listeners("flight=2,pg=1"),
            [(Protocol::Pg, 1), (Protocol::Flight, 2)]
        );
    }

    #[test]
    fn entry_without_port_is_the_default() {
        assert_eq!(
            listeners("pg"),
            [(Protocol::Pg, 5433), (Protocol::Flight, 50051)]
        );
        assert_eq!(listeners("pg=off,flight"), [(Protocol::Flight, 50051)]);
    }

    #[test]
    fn off_turns_a_protocol_off() {
        assert_eq!(listeners("pg=off"), [(Protocol::Flight, 50051)]);
        assert_eq!(listeners("pg=0,flight=off"), [(Protocol::Pg, 0)]);
    }

    #[test]
    fn every_protocol_off() {
        rejected("pg=off,flight=off", &["at least one"]);
    }

    #[test]
    fn unknown_names() {
        rejected("http=8080", &["http", "pg", "flight"]);
    }

    #[test]
    fn duplicates() {
        rejected("pg=0,pg=0", &["pg", "twice"]);
        rejected("pg=0,pg=off", &["pg", "twice"]);
        rejected("pg,pg=1", &["pg"]);
    }

    #[test]
    fn bad_ports() {
        rejected("pg=70000", &["pg=70000"]);
        rejected("flight=abc", &["flight=abc"]);
        rejected("pg=", &["pg="]);
        rejected("pg=-1", &["pg=-1"]);
        rejected("pg=OFF", &["pg=OFF"]);
        rejected("pg=127.0.0.1:off", &["pg=127.0.0.1:off"]);
    }

    #[test]
    fn empty_entries() {
        rejected("", &["empty"]);
        rejected("pg=0,", &["empty"]);
        rejected(",pg", &["empty"]);
    }

    #[test]
    fn other_hosts() {
        for value in [
            "pg=0.0.0.0:5433",
            "flight=localhost:0",
            "pg=[::1]:5433",
            "pg=::1:5433",
            "pg=10.0.0.1:5433",
        ] {
            rejected(value, &["127.0.0.1"]);
        }
    }
}
