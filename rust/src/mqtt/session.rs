//! The MQTT 5 protocol over an open connection, as far as a client needs it
//! that only publishes and wants every value acknowledged.

use std::{collections::VecDeque, convert::Infallible, io, time::Duration};

use bytes::BytesMut;
use rumqttc::v5::mqttbytes::{
    Error as EncodeError, QoS,
    v5::{ConnAckProperties, ConnectReturnCode, Packet, PingReq, PubAck, PubComp, PubRec, Publish},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    time::{Instant, sleep_until, timeout},
};
use tracing::error;

use super::{
    Retain,
    answer::{Answer, Reason},
    network::{LIMIT, Stream},
    outbox::{Message, Outbox},
};

/// After how long without an answer the broker is asked for one. It closes the
/// connection if it hears nothing for one and a half times as long.
pub const KEEP_ALIVE: Duration = Duration::from_secs(60);

/// Why the broker does not or no longer take values.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Io(#[from] io::Error),
    #[error("no answer within {LIMIT:?}")]
    NoAnswer,
    #[error("the broker takes no more data")]
    Stuck,
    #[error("closed by the broker")]
    Closed,
    #[error("closed by the broker: {0}")]
    ClosedFor(Reason),
    #[error("the broker refuses the connection: {0:?}")]
    Refused(ConnectReturnCode),
    /// The broker lacks something without which no value can be delivered.
    #[error("the broker does not support {0}")]
    Unsupported(&'static str),
    #[error("not MQTT 5: {0}")]
    Protocol(#[from] EncodeError),
    #[error("an answer that nothing was asked for")]
    Unexpected,
}

/// A connection that the broker accepted.
pub struct Session<S> {
    stream: S,
    received: BytesMut,
    /// The packet ids and topics the broker did not answer to, the oldest first.
    unanswered: VecDeque<(u16, String)>,
    last_id: u16,
    limits: Limits,
}

/// What the broker asks for when it accepts the connection.
struct Limits {
    /// How many values it takes before it has answered to the first one.
    unanswered: usize,
    packet_size: usize,
    keep_alive: Duration,
}

impl<S: Stream> Session<S> {
    /// Sends the request to connect and waits for the answer.
    pub async fn start(mut stream: S, request: &[u8]) -> Result<Self, Error> {
        let mut received = BytesMut::new();
        let answer = timeout(LIMIT, async {
            stream.write_all(request).await?;
            stream.flush().await?;
            answer(&mut stream, &mut received).await
        })
        .await
        .unwrap_or(Err(Error::NoAnswer))?;

        let accepted = match answer {
            Answer::Connection(answer) if answer.code == ConnectReturnCode::Success => answer,
            Answer::Connection(answer) => return Err(Error::Refused(answer.code)),
            Answer::OldConnection => return Err(Error::Unsupported("MQTT 5")),
            Answer::Close(reason) => return Err(Error::ClosedFor(reason)),
            _ => return Err(Error::Unexpected),
        };
        Ok(Self {
            stream,
            received,
            unanswered: VecDeque::new(),
            last_id: 0,
            limits: Limits::new(accepted.properties.as_ref())?,
        })
    }

    /// Delivers the values in the outbox until the connection ends.
    pub async fn run(mut self, outbox: &Outbox) -> Error {
        let Err(error) = self.deliver(outbox).await;
        if !matches!(error, Error::Io(_)) {
            return error;
        }
        // Maybe the broker closed the connection while a value was sent. Then
        // its last answers, which can say why, are not read yet.
        while let Ok(Ok(answer)) =
            timeout(LIMIT, answer(&mut self.stream, &mut self.received)).await
        {
            if let Err(error) = self.handle(&answer, outbox) {
                return error;
            }
        }
        error
    }

    async fn deliver(&mut self, outbox: &Outbox) -> Result<Infallible, Error> {
        let mut deadline = Instant::now() + self.limits.keep_alive;
        let mut pinged = false;
        loop {
            let may_send = self.unanswered.len() < self.limits.unanswered;
            // Whatever is not ready is dropped, which loses nothing: neither
            // bytes that were read nor a value in the outbox.
            tokio::select! {
                answer = answer(&mut self.stream, &mut self.received) => {
                    let answer = answer?;
                    if let Some(reply) = self.handle(&answer, outbox)? {
                        self.send(&reply).await?;
                    }
                    // A message answers nothing. If it counted, a broker that
                    // sends many would get no ping and close the connection.
                    if matches!(answer, Answer::Value { .. } | Answer::Pong) {
                        deadline = Instant::now() + self.limits.keep_alive;
                        pinged = false;
                    }
                }
                (topic, message) = outbox.next(), if may_send => {
                    self.publish(topic, message, outbox).await?;
                }
                () = sleep_until(deadline) => {
                    if pinged {
                        return Err(Error::NoAnswer);
                    }
                    self.send(&Packet::PingReq(PingReq)).await?;
                    deadline = Instant::now() + LIMIT;
                    pinged = true;
                }
            }
        }
    }

    async fn publish(
        &mut self,
        topic: String,
        message: Message,
        outbox: &Outbox,
    ) -> Result<(), Error> {
        let id = self.next_id();
        let mut publish = Publish::new(topic.as_str(), QoS::AtLeastOnce, message.value, None);
        publish.retain = message.retain == Retain::Retain;
        publish.pkid = id;
        let packet = Packet::Publish(publish);

        // The broker would end the connection, again and again.
        if packet.size() > self.limits.packet_size {
            error!(topic, "MQTT value is larger than the broker accepts");
            outbox.settle(&topic);
            return Ok(());
        }
        self.unanswered.push_back((id, topic));
        self.send(&packet).await
    }

    /// The next packet id that no unanswered value has. There is one, as fewer
    /// values than ids can be unanswered.
    fn next_id(&mut self) -> u16 {
        loop {
            self.last_id = self.last_id.checked_add(1).unwrap_or(1);
            if !self.unanswered.iter().any(|(id, _)| *id == self.last_id) {
                return self.last_id;
            }
        }
    }

    /// With a limit, as a broker that hangs takes no more data at some point,
    /// and nothing else happens until this returns.
    async fn send(&mut self, packet: &Packet) -> Result<(), Error> {
        let mut bytes = BytesMut::new();
        packet.write(&mut bytes, None)?;
        timeout(self.limits.keep_alive, async {
            self.stream.write_all(&bytes).await?;
            self.stream.flush().await
        })
        .await
        .map_err(|_| Error::Stuck)??;
        Ok(())
    }

    /// Settles the value the broker answers to. A message is ignored, but the
    /// broker gets the reply it waits for. Otherwise it stops at some point or
    /// closes the connection.
    fn handle(&mut self, answer: &Answer, outbox: &Outbox) -> Result<Option<Packet>, Error> {
        match *answer {
            Answer::Value { id, reason } => {
                let position = self.unanswered.iter().position(|(sent, _)| *sent == id);
                let sent = position.and_then(|position| self.unanswered.remove(position));
                if let Some((_, topic)) = sent {
                    // Also a value that is refused is done: sending it again
                    // would not change the answer.
                    if reason.is_error() {
                        report_refused(&topic, reason);
                    }
                    outbox.settle(&topic);
                }
                Ok(None)
            }
            Answer::Message { id, qos } => Ok(match qos {
                QoS::AtMostOnce => None,
                QoS::AtLeastOnce => Some(Packet::PubAck(PubAck::new(id, None))),
                QoS::ExactlyOnce => Some(Packet::PubRec(PubRec::new(id, None))),
            }),
            Answer::Release { id } => Ok(Some(Packet::PubComp(PubComp::new(id, None)))),
            Answer::Pong => Ok(None),
            Answer::Close(reason) => Err(Error::ClosedFor(reason)),
            Answer::Connection(_) | Answer::OldConnection | Answer::Unexpected => {
                Err(Error::Unexpected)
            }
        }
    }
}

pub fn report_refused(topic: &str, reason: Reason) {
    error!(topic, %reason, "MQTT broker refuses a value");
}

impl Limits {
    /// Fails if the broker lacks what delivery needs. If it cannot acknowledge a
    /// value, none counts as delivered, and if it cannot retain one, later
    /// subscribers never learn the state. It would close the connection as soon
    /// as it got the first value.
    fn new(properties: Option<&ConnAckProperties>) -> Result<Self, Error> {
        if properties.is_some_and(|properties| properties.max_qos == Some(0)) {
            return Err(Error::Unsupported("QoS 1"));
        }
        if properties.is_some_and(|properties| properties.retain_available == Some(0)) {
            return Err(Error::Unsupported("retained messages"));
        }

        let unanswered = properties.and_then(|properties| properties.receive_max);
        let packet_size = properties.and_then(|properties| properties.max_packet_size);
        // 0 turns the keep alive off, but a lost connection has to be noticed.
        let keep_alive = properties
            .and_then(|properties| properties.server_keep_alive)
            .filter(|seconds| *seconds > 0)
            .map_or(KEEP_ALIVE, |seconds| Duration::from_secs(seconds.into()));
        Ok(Self {
            unanswered: unanswered.unwrap_or(u16::MAX).max(1).into(),
            packet_size: packet_size.map_or(usize::MAX, |size| size as usize),
            keep_alive: keep_alive.min(KEEP_ALIVE),
        })
    }
}

/// Waits for the next answer. Dropping this loses nothing: what was read stays
/// in `received`.
async fn answer(stream: &mut impl Stream, received: &mut BytesMut) -> Result<Answer, Error> {
    loop {
        if let Some(answer) = Answer::read(received)? {
            return Ok(answer);
        }
        if stream.read_buf(received).await? == 0 {
            return Err(Error::Closed);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::error::Error as StdError;

    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt, DuplexStream, duplex, split},
        time::sleep,
    };

    use super::{
        Duration, Error, Infallible, Instant, KEEP_ALIVE, LIMIT, Message, Outbox, Retain, Session,
        VecDeque, timeout,
    };
    use crate::mqtt::outbox::Refusal;

    type Result<T> = std::result::Result<T, Box<dyn StdError>>;

    const PING: [u8; 2] = [0xC0, 0];
    const PONG: [u8; 2] = [0xD0, 0];

    /// A session, and the broker's end of its connection, which holds `buffer`
    /// bytes that were not read. Its answer to the request has `properties`.
    async fn session(
        buffer: usize,
        properties: &[u8],
    ) -> Result<(Session<DuplexStream>, DuplexStream)> {
        let (stream, mut broker) = duplex(buffer);
        let length = u8::try_from(properties.len())?;
        broker.write_all(&[0x20, length + 3, 0, 0, length]).await?;
        broker.write_all(properties).await?;
        let session = Session::start(stream, b"request").await?;
        broker.read_exact(&mut [0; 7]).await?;
        Ok((session, broker))
    }

    fn put(outbox: &Outbox, topic: &str, value: String) {
        let retain = Retain::Retain;
        outbox.put(topic.to_owned(), Message { value, retain });
    }

    #[tokio::test(start_paused = true)]
    async fn notices_that_the_broker_does_not_answer_any_more() -> Result<()> {
        const SERVER_KEEP_ALIVE: u8 = 0x13;
        for (properties, keep_alive) in [
            (&[][..], KEEP_ALIVE),
            (&[SERVER_KEEP_ALIVE, 0, 20], Duration::from_secs(20)),
            (&[SERVER_KEEP_ALIVE, 1, 0], KEEP_ALIVE),
            (&[SERVER_KEEP_ALIVE, 0, 0], KEEP_ALIVE),
        ] {
            let (session, mut broker) = session(1024, properties).await?;
            let start = Instant::now();
            let broker = async {
                let mut ping = [0; 2];
                broker.read_exact(&mut ping).await?;
                assert_eq!(
                    (ping, start.elapsed().as_secs()),
                    (PING, keep_alive.as_secs())
                );
                broker.write_all(&PONG).await?;
                broker.read_exact(&mut ping).await?;
                assert_eq!(ping, PING);
                assert_eq!(start.elapsed().as_secs(), 2 * keep_alive.as_secs());
                // The connection stays open, but there is no answer.
                Ok::<_, Box<dyn StdError>>(broker)
            };
            let outbox = Outbox::default();
            let (ended, broker) = tokio::join!(session.run(&outbox), broker);
            broker?;
            assert_eq!(ended.to_string(), "no answer within 10s");
            assert_eq!(
                start.elapsed().as_secs(),
                (2 * keep_alive + LIMIT).as_secs()
            );
        }
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn takes_no_message_for_an_answer() -> Result<()> {
        const MESSAGE: [u8; 7] = [0x30, 5, 0, 1, b't', 0, b'1'];
        let (session, broker) = session(1024, &[]).await?;
        let (mut from_client, mut to_client) = split(broker);
        let start = Instant::now();
        let messages = async {
            for _ in 0..20 {
                to_client.write_all(&MESSAGE).await?;
                sleep(Duration::from_secs(7)).await;
            }
            Err::<Infallible, _>("the connection goes on without an answer".into())
        };
        let ping = async {
            let mut ping = [0; 2];
            from_client.read_exact(&mut ping).await?;
            assert_eq!((ping, start.elapsed()), (PING, KEEP_ALIVE));
            // The connection stays open, but there is no answer.
            Ok::<_, Box<dyn StdError>>(from_client)
        };
        let outbox = Outbox::default();
        let ended = async { tokio::join!(session.run(&outbox), ping) };
        let (ended, from_client) = tokio::select! {
            ended = ended => ended,
            Err(error) = messages => return Err(error),
        };
        from_client?;
        assert_eq!(ended.to_string(), "no answer within 10s");
        assert_eq!(start.elapsed(), KEEP_ALIVE + LIMIT);
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn notices_that_the_broker_takes_no_more_data() -> Result<()> {
        let (session, _broker) = session(64, &[]).await?;
        let outbox = Outbox::default();
        put(&outbox, "large", "x".repeat(100));
        let start = Instant::now();
        assert_eq!(
            session.run(&outbox).await.to_string(),
            "the broker takes no more data"
        );
        assert_eq!(start.elapsed().as_secs(), KEEP_ALIVE.as_secs());
        Ok(())
    }

    #[tokio::test]
    async fn takes_the_last_answers_also_if_a_value_cannot_be_sent_any_more() -> Result<()> {
        // Which of the two is noticed first is random.
        for _ in 0..32 {
            let (mut session, mut broker) = session(1024, &[]).await?;
            let outbox = Outbox::default();
            for topic in ["a", "c"] {
                put(&outbox, topic, "1".to_owned());
                let (topic, message) = outbox.next().await;
                session.publish(topic, message, &outbox).await?;
            }
            put(&outbox, "b", "1".to_owned());
            broker.write_all(&[0x40, 2, 0, 1, 0xE0, 1, 0x87]).await?;
            drop(broker);

            assert_eq!(
                session.run(&outbox).await.to_string(),
                "closed by the broker: NotAuthorized"
            );
            // All but the one that was answered.
            assert_eq!(outbox.connection_lost(Refusal::Unknown), None);
            assert_eq!(outbox.next().await.0, "b");
            assert_eq!(outbox.next().await.0, "c");
            assert!(timeout(Duration::ZERO, outbox.next()).await.is_err());
        }
        Ok(())
    }

    #[tokio::test(start_paused = true)]
    async fn does_not_wait_for_the_answer_to_the_request_forever() -> Result<()> {
        let (stream, _broker) = duplex(1024);
        let start = Instant::now();
        let session = Session::start(stream, b"request").await;
        assert!(matches!(session, Err(Error::NoAnswer)));
        assert_eq!(start.elapsed(), LIMIT);
        Ok(())
    }

    #[tokio::test]
    async fn uses_no_packet_id_twice() -> Result<()> {
        let (mut session, _broker) = session(1024, &[]).await?;
        session.unanswered = VecDeque::from([(1, "a".to_owned()), (2, "b".to_owned())]);
        session.last_id = u16::MAX - 1;
        assert_eq!(session.next_id(), u16::MAX);
        assert_eq!(session.next_id(), 3);
        Ok(())
    }
}
