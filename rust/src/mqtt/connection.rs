//! Keeps a connection to the broker, over which a [`Session`] delivers what is
//! in the [`Outbox`].

use std::{io, sync::Arc, time::Duration};

use rumqttc::v5::mqttbytes::v5::ConnectReturnCode;
use tokio::time::{Instant, sleep};
use tracing::{error, info, warn};

use super::{
    answer::Reason,
    network,
    options::Options,
    outbox::{Outbox, Refusal},
    session::{self, Session},
};

/// How long to wait before the next connection.
pub struct Backoff {
    shortest: Duration,
    longest: Duration,
    next: Duration,
}

impl Backoff {
    pub const fn new(shortest: Duration, longest: Duration) -> Self {
        Self {
            shortest,
            longest,
            next: shortest,
        }
    }

    /// The time to wait, which doubles from one call to the next.
    fn wait(&mut self) -> Duration {
        let wait = self.next;
        self.next = (wait * 2).min(self.longest);
        wait
    }

    /// Starts over, unless the connection was too short to prove that the
    /// broker keeps it. Otherwise a broker that drops every connection at once
    /// would be asked for a new one every second.
    fn connection_lasted(&mut self, duration: Duration) {
        if duration >= self.longest {
            self.next = self.shortest;
        }
    }
}

/// Why there is no connection any more.
pub enum Ended {
    /// The broker cannot be reached.
    Unreachable(io::Error),
    /// The broker was reached, but does not take values.
    NotConnected(session::Error),
    /// There was a connection, and it was lost.
    Dropped {
        error: session::Error,
        lasted: Duration,
    },
}

impl Ended {
    /// The reason the broker gave.
    const fn reason(&self) -> Option<Reason> {
        match self {
            Self::Dropped {
                error: session::Error::ClosedFor(reason),
                ..
            } => Some(*reason),
            _ => None,
        }
    }
}

/// Connects again and again, for as long as the runtime runs. Whatever ends a
/// connection, a bug in it included, ends neither the program nor the attempts:
/// the logging of the car has to go on without MQTT.
pub async fn keep<C>(connect: impl Fn() -> C + Send, outbox: Arc<Outbox>, mut backoff: Backoff)
where
    C: Future<Output = Ended> + Send + 'static,
{
    let mut reported = None;
    loop {
        // A task of its own, so that a panic ends only this connection.
        let ended = tokio::spawn(connect()).await;
        let reason = ended.as_ref().ok().and_then(Ended::reason);
        let refused = outbox.connection_lost(reason.map_or(Refusal::Unknown, Reason::refusal));
        if let (Some(topic), Some(reason)) = (refused, reason) {
            session::report_refused(&topic, reason);
        }

        match ended {
            Ok(Ended::Dropped { error, lasted }) => {
                warn!(%error, "MQTT connection has been dropped");
                reported = None;
                backoff.connection_lasted(lasted);
            }
            Ok(Ended::Unreachable(error)) => once(&mut reported, error.to_string(), || {
                warn!(%error, "MQTT connection failed");
            }),
            Ok(Ended::NotConnected(error)) => {
                once(&mut reported, error.to_string(), || report(&error));
            }
            Err(error) => error!(%error, "MQTT client crashed"),
        }

        sleep(backoff.wait()).await;
    }
}

/// Logs a reason once, not at every attempt.
fn once(reported: &mut Option<String>, reason: String, log: impl FnOnce()) {
    if reported.as_ref() != Some(&reason) {
        log();
        *reported = Some(reason);
    }
}

fn report(error: &session::Error) {
    match error {
        session::Error::Refused(
            reason @ (ConnectReturnCode::ServerUnavailable
            | ConnectReturnCode::ServerBusy
            | ConnectReturnCode::ConnectionRateExceeded),
        ) => warn!(?reason, "MQTT broker refuses the connection for now"),
        session::Error::Refused(reason) => {
            error!(?reason, "MQTT broker refuses the connection");
        }
        session::Error::Unsupported(missing) => {
            error!(missing, "MQTT broker does not support what TeslaMate needs");
        }
        // A broker without MQTT 5 may also close the connection without a word.
        error => warn!(%error, "MQTT connection failed; the broker has to support MQTT 5"),
    }
}

/// Connects and delivers the values in the outbox until the connection ends.
pub async fn connect(options: Options, outbox: Arc<Outbox>) -> Ended {
    let stream = match network::open(&options).await {
        Ok(stream) => stream,
        Err(error) => return Ended::Unreachable(error),
    };
    let session = match Session::start(stream, &options.request).await {
        Ok(session) => session,
        Err(error) => return Ended::NotConnected(error),
    };
    info!("MQTT connection has been established");
    let connected = Instant::now();

    Ended::Dropped {
        error: session.run(&outbox).await,
        lasted: connected.elapsed(),
    }
}

#[cfg(test)]
mod tests {
    use super::{Backoff, Duration};

    const SECOND: Duration = Duration::from_secs(1);

    #[test]
    fn doubles_the_time_between_two_attempts_up_to_the_longest() {
        let mut backoff = Backoff::new(SECOND, 5 * SECOND);
        let waits: Vec<Duration> = (0..5).map(|_| backoff.wait()).collect();
        assert_eq!(waits, [1, 2, 4, 5, 5].map(|seconds| seconds * SECOND));
    }

    #[test]
    fn starts_over_only_after_a_connection_that_lasted() {
        let mut backoff = Backoff::new(SECOND, 5 * SECOND);
        backoff.wait();
        backoff.connection_lasted(4 * SECOND);
        assert_eq!(backoff.wait(), 2 * SECOND);
        backoff.connection_lasted(5 * SECOND);
        assert_eq!(backoff.wait(), SECOND);
    }
}
