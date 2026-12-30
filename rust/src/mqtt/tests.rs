//! The delivery as the broker sees it: every test runs against a broker that
//! listens on this machine, decodes every packet and answers only what the
//! test tells it to.

use std::{
    error::Error,
    io,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};

use bytes::BytesMut;
use ring::{
    rand::SystemRandom,
    signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair},
};
use rumqttc::v5::mqttbytes::{
    Error as DecodeError, QoS,
    v5::{
        ConnAck, ConnAckProperties, Connect, ConnectReturnCode, Login, Packet, PubAck,
        PubAckReason, PubComp, PubRec, PubRel, Publish,
    },
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    time::{sleep, timeout},
};
use tokio_rustls::{
    TlsAcceptor,
    rustls::{
        ServerConfig, SupportedProtocolVersion,
        crypto::ring::{default_provider, sign::any_supported_type},
        pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer},
        sign::{CertifiedKey, SingleCertAndKey},
        version::{TLS12, TLS13},
    },
};
use tracing::subscriber::DefaultGuard;
use tracing_subscriber::fmt::MakeWriter;

use super::{
    Config, Publisher, Retain,
    connection::{self, Backoff},
    options,
    outbox::Outbox,
    start,
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

/// How long a test waits for something that has to happen.
const LIMIT: Duration = Duration::from_secs(5);

/// How long a test waits to see that something does not happen.
const SILENCE: Duration = Duration::from_millis(150);

struct Broker(TcpListener);

impl Broker {
    async fn start() -> Result<Self> {
        Ok(Self(TcpListener::bind(("127.0.0.1", 0)).await?))
    }

    /// A publisher that connects to this broker, and again 10 ms after a
    /// connection ended.
    fn publisher(&self) -> Result<Publisher> {
        let options = options::from_config(self.config()?)?;
        let outbox = Arc::new(Outbox::default());
        let connect = {
            let outbox = Arc::clone(&outbox);
            move || connection::connect(options.clone(), Arc::clone(&outbox))
        };
        tokio::spawn(connection::keep(connect, Arc::clone(&outbox), backoff()));
        Ok(Publisher { outbox })
    }

    /// The settings of the app with this broker as the only one that is set.
    fn config(&self) -> Result<Config> {
        Ok(Config {
            username: None,
            password: None,
            tls: false,
            tls_accept_invalid_certs: false,
            host: "127.0.0.1".to_owned(),
            port: Some(self.0.local_addr()?.port()),
            ipv6: false,
        })
    }

    async fn stream(&self) -> Result<TcpStream> {
        Ok(timeout(LIMIT, self.0.accept()).await??.0)
    }

    /// The next client, whose request to connect is not answered yet.
    async fn client(&self) -> Result<Client> {
        let stream = self.stream().await?;
        let (client, ..) = Client::new(stream).await?;
        Ok(client)
    }

    /// The next client, connected.
    async fn connected(&self) -> Result<Client> {
        let mut client = self.client().await?;
        client.answer(ConnectReturnCode::Success, None).await?;
        Ok(client)
    }
}

const fn backoff() -> Backoff {
    Backoff::new(Duration::from_millis(10), Duration::from_millis(10))
}

struct Client<S = TcpStream> {
    stream: S,
    received: BytesMut,
}

impl<S: AsyncRead + AsyncWrite + Unpin> Client<S> {
    /// The client at the other end of `stream` and its request to connect.
    async fn new(stream: S) -> Result<(Self, Connect, Option<Login>)> {
        let mut client = Self {
            stream,
            received: BytesMut::new(),
        };
        match client.packet().await? {
            Packet::Connect(request, None, login) => Ok((client, request, login)),
            packet => Err(format!("not a request to connect: {packet:?}").into()),
        }
    }

    async fn packet(&mut self) -> Result<Packet> {
        timeout(LIMIT, async {
            loop {
                match Packet::read(&mut self.received, None) {
                    Ok(packet) => return Ok(packet),
                    Err(DecodeError::InsufficientBytes(_)) => {}
                    Err(error) => return Err(error.into()),
                }
                if self.stream.read_buf(&mut self.received).await? == 0 {
                    return Err("the client closed the connection".into());
                }
            }
        })
        .await?
    }

    async fn send(&mut self, packet: Packet) -> Result<()> {
        let bytes = encode(&packet)?;
        self.send_bytes(&bytes).await
    }

    async fn send_bytes(&mut self, bytes: &[u8]) -> Result<()> {
        Ok(self.stream.write_all(bytes).await?)
    }

    /// Answers the request to connect.
    async fn answer(
        &mut self,
        code: ConnectReturnCode,
        properties: Option<ConnAckProperties>,
    ) -> Result<()> {
        self.send(Packet::ConnAck(ConnAck {
            session_present: false,
            code,
            properties,
        }))
        .await
    }

    async fn value(&mut self) -> Result<Publish> {
        match self.packet().await? {
            Packet::Publish(publish) => Ok(publish),
            packet => Err(format!("not a value: {packet:?}").into()),
        }
    }

    /// The next value as `topic=value`, which the broker acknowledges.
    async fn acknowledged(&mut self) -> Result<String> {
        let value = self.value().await?;
        self.acknowledge(&value, PubAckReason::Success).await?;
        text(&value)
    }

    async fn acknowledge(&mut self, value: &Publish, reason: PubAckReason) -> Result<()> {
        self.send(acknowledgement(value, reason)).await
    }

    /// Whether the client sends nothing for a while.
    async fn is_silent(&mut self) -> bool {
        timeout(SILENCE, self.packet()).await.is_err()
    }
}

fn acknowledgement(value: &Publish, reason: PubAckReason) -> Packet {
    let mut answer = PubAck::new(value.pkid, None);
    answer.reason = reason;
    Packet::PubAck(answer)
}

fn encode(packet: &Packet) -> Result<BytesMut> {
    let mut bytes = BytesMut::new();
    packet.write(&mut bytes, None)?;
    Ok(bytes)
}

fn text(value: &Publish) -> Result<String> {
    let topic = std::str::from_utf8(&value.topic)?;
    let payload = std::str::from_utf8(&value.payload)?;
    Ok(format!("{topic}={payload}"))
}

/// What is logged while this lives. The tests run on one thread, on which all
/// tasks run, too.
#[derive(Clone, Default)]
struct Logs(Arc<Mutex<Vec<u8>>>);

impl Logs {
    fn capture() -> (Self, DefaultGuard) {
        let logs = Self::default();
        let subscriber = tracing_subscriber::fmt()
            .with_writer(logs.clone())
            .with_ansi(false)
            .with_target(false)
            .without_time()
            .finish();
        (logs, tracing::subscriber::set_default(subscriber))
    }

    fn lines(&self) -> Vec<String> {
        let logs = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        String::from_utf8_lossy(&logs)
            .lines()
            .map(|line| line.trim_start().to_owned())
            .collect()
    }
}

impl Logs {
    /// Waits for the first line.
    async fn first(&self) -> Result<String> {
        let first = timeout(LIMIT, async {
            loop {
                if let Some(line) = self.lines().into_iter().next() {
                    return line;
                }
                sleep(Duration::from_millis(5)).await;
            }
        });
        Ok(first.await?)
    }
}

impl io::Write for Logs {
    fn write(&mut self, line: &[u8]) -> io::Result<usize> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .extend_from_slice(line);
        Ok(line.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl MakeWriter<'_> for Logs {
    type Writer = Self;

    fn make_writer(&self) -> Self {
        self.clone()
    }
}

#[tokio::test]
async fn delivers_a_value_until_the_broker_acknowledges_it() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("state", "online", Retain::Retain);
    let value = client.value().await?;
    assert_eq!(text(&value)?, "state=online");
    assert_eq!((value.qos, value.retain), (QoS::AtLeastOnce, true));
    drop(client);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    // Sent only once the acknowledgement has arrived.
    publisher.publish("state", "", Retain::NoRetain);
    let value = client.value().await?;
    assert_eq!(text(&value)?, "state=");
    assert_eq!((value.qos, value.retain), (QoS::AtLeastOnce, false));
    drop(client);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=");
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn delivers_everything_published_while_the_broker_was_away() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let topics = 300;
    for topic in 0..topics {
        publisher.publish(format!("t/{topic}"), "old", Retain::Retain);
        publisher.publish(format!("t/{topic}"), "new", Retain::Retain);
    }

    let mut client = broker.connected().await?;
    for topic in 0..topics {
        assert_eq!(client.acknowledged().await?, format!("t/{topic}=new"));
    }
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn delivers_a_burst_over_an_open_connection() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);

    let topics = 300;
    for topic in 0..topics {
        publisher.publish(format!("t/{topic}"), "1", Retain::Retain);
    }
    for topic in 0..topics {
        assert_eq!(client.acknowledged().await?, format!("t/{topic}=1"));
    }
    Ok(())
}

#[tokio::test]
async fn sends_a_newer_value_only_after_the_answer_to_the_last_one() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("speed", "1", Retain::Retain);
    let first = client.value().await?;
    assert_eq!(text(&first)?, "speed=1");
    publisher.publish("speed", "2", Retain::Retain);
    publisher.publish("speed", "3", Retain::Retain);
    publisher.publish("power", "1", Retain::Retain);
    assert_eq!(client.acknowledged().await?, "power=1");
    assert!(client.is_silent().await);

    client.acknowledge(&first, PubAckReason::Success).await?;
    assert_eq!(client.acknowledged().await?, "speed=3");
    Ok(())
}

#[tokio::test]
async fn sends_only_the_newer_value_over_the_next_connection() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("speed", "1", Retain::Retain);
    assert_eq!(text(&client.value().await?)?, "speed=1");
    publisher.publish("speed", "2", Retain::Retain);
    drop(client);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "speed=2");
    assert!(client.is_silent().await);
    Ok(())
}

/// The Elixir app does this at every start, see
/// `elixir/test/fixtures/contracts/mqtt_publishing.json`.
#[tokio::test]
async fn clears_a_retained_value_before_the_topic_is_no_longer_retained() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("healthy", "", Retain::Retain);
    publisher.publish("healthy", "true", Retain::NoRetain);

    let mut client = broker.connected().await?;
    for (expected, retain) in [("healthy=", true), ("healthy=true", false)] {
        let value = client.value().await?;
        assert_eq!((text(&value)?.as_str(), value.retain), (expected, retain));
        client.acknowledge(&value, PubAckReason::Success).await?;
    }
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn a_value_the_broker_closes_the_connection_for_holds_up_no_other() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("forbidden", "1", Retain::Retain);
    publisher.publish("speed", "1", Retain::Retain);

    let mut client = broker.connected().await?;
    assert_eq!(text(&client.value().await?)?, "forbidden=1");
    drop(client);

    // Neither the others that waited nor those that are published before there
    // is a connection again.
    for speed in ["2", "3"] {
        let mut client = broker.client().await?;
        publisher.publish("speed", speed, Retain::Retain);
        publisher.publish(format!("new/{speed}"), "1", Retain::Retain);
        client.answer(ConnectReturnCode::Success, None).await?;
        assert_eq!(client.acknowledged().await?, format!("speed={speed}"));
        assert_eq!(client.acknowledged().await?, format!("new/{speed}=1"));
        assert_eq!(text(&client.value().await?)?, "forbidden=1");
    }
    Ok(())
}

#[tokio::test]
async fn values_do_not_interrupt_the_attempt_to_connect() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.client().await?;

    // A broker that takes its time, while the car reports its speed.
    for speed in 0..40 {
        publisher.publish("speed", speed.to_string(), Retain::Retain);
        sleep(Duration::from_millis(5)).await;
    }

    client.answer(ConnectReturnCode::Success, None).await?;
    assert_eq!(client.acknowledged().await?, "speed=39");
    Ok(())
}

#[tokio::test]
async fn an_invalid_topic_does_not_keep_other_values_from_being_published() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    let invalid = [
        "a/#",
        "a/+",
        "",
        &"a".repeat(65_536),
        // Control characters.
        "a\0",
        "a\r",
        "a\u{1F}",
        "a\u{7F}",
        "a\u{9F}",
        // Those that Unicode never assigns.
        "a\u{FDD0}",
        "a\u{FDEF}",
        "a\u{FFFE}",
        "a\u{10FFFF}",
    ];
    for topic in invalid {
        publisher.publish(topic, "secret", Retain::Retain);
    }
    for topic in ["a", "a b", "\u{A0}\u{FDCF}\u{FDF0}\u{FFFD}\u{1F697}"] {
        publisher.publish(topic, "1", Retain::Retain);
        assert_eq!(client.acknowledged().await?, format!("{topic}=1"));
    }
    assert!(client.is_silent().await);

    let refused = logs
        .lines()
        .iter()
        .filter(|line| line.starts_with("ERROR not a valid MQTT topic"))
        .count();
    assert_eq!(refused, invalid.len());
    Ok(())
}

#[tokio::test]
async fn drops_a_value_the_broker_refuses_and_logs_its_topic_only() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    publisher.publish("location", "52.5,13.4", Retain::Retain);
    let value = client.value().await?;
    client
        .acknowledge(&value, PubAckReason::NotAuthorized)
        .await?;
    assert!(client.is_silent().await);
    drop(client);

    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);
    publisher.publish("location", "52.6,13.5", Retain::Retain);
    assert_eq!(client.acknowledged().await?, "location=52.6,13.5");

    let error = "ERROR MQTT broker refuses a value topic=\"location\" reason=NotAuthorized";
    assert!(logs.lines().iter().any(|line| line == error));
    assert!(!logs.lines().join("\n").contains("52.5"));
    Ok(())
}

/// mosquitto does this with a value over its `message_size_limit`.
#[tokio::test]
async fn drops_a_value_refused_with_a_reason_that_mqtt_5_has_not_for_values() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    for topic in ["a", "large", "b"] {
        publisher.publish(topic, "1", Retain::Retain);
    }

    let mut client = broker.connected().await?;
    let first = client.value().await?;
    let [high, low] = client.value().await?.pkid.to_be_bytes();
    let mut answers = encode(&acknowledgement(&first, PubAckReason::Success))?;
    answers.extend_from_slice(&[0x40, 3, high, low, 0x95]);
    client.send_bytes(&answers).await?;

    // It costs no connection.
    assert_eq!(client.acknowledged().await?, "b=1");
    assert!(client.is_silent().await);
    let error = "ERROR MQTT broker refuses a value topic=\"large\" reason=PacketTooLarge";
    assert!(logs.lines().iter().any(|line| line == error));
    Ok(())
}

#[tokio::test]
async fn takes_the_answers_right_before_the_end_of_the_connection() -> Result<()> {
    const SERVER_SHUTTING_DOWN: u8 = 0x8B;
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    for topic in ["a", "b", "c", "d"] {
        publisher.publish(topic, "1", Retain::Retain);
    }

    let mut client = broker.connected().await?;
    let (first, second) = (client.value().await?, client.value().await?);
    let mut answers = encode(&acknowledgement(&first, PubAckReason::Success))?;
    answers.extend(encode(&acknowledgement(
        &second,
        PubAckReason::NotAuthorized,
    ))?);
    answers.extend([0xE0, 1, SERVER_SHUTTING_DOWN]);
    client.send_bytes(&answers).await?;

    // Those without an answer are not refused.
    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "d=1");
    assert_eq!(client.acknowledged().await?, "c=1");
    assert!(client.is_silent().await);
    let refused: Vec<String> = logs
        .lines()
        .into_iter()
        .filter(|line| line.contains("refuses a value"))
        .collect();
    let error = "ERROR MQTT broker refuses a value topic=\"b\" reason=NotAuthorized";
    assert_eq!(refused, [error]);
    Ok(())
}

/// EMQX does this with `authorization.deny_action = disconnect`.
#[tokio::test]
async fn drops_a_value_the_broker_refuses_by_closing_the_connection() -> Result<()> {
    // With and without the length of the properties, both allowed by MQTT 5.
    for disconnect in [&[0xE0, 2, 0x87, 0][..], &[0xE0, 1, 0x87]] {
        let (logs, _guard) = Logs::capture();
        let broker = Broker::start().await?;
        let publisher = broker.publisher()?;
        publisher.publish("forbidden", "1", Retain::Retain);
        publisher.publish("a", "1", Retain::Retain);

        // The reason can also mean something else, so the value gets a second
        // chance.
        let mut client = broker.connected().await?;
        assert_eq!(text(&client.value().await?)?, "forbidden=1");
        client.send_bytes(disconnect).await?;

        let mut client = broker.connected().await?;
        assert_eq!(client.acknowledged().await?, "a=1");
        assert_eq!(text(&client.value().await?)?, "forbidden=1");
        client.send_bytes(disconnect).await?;

        let mut client = broker.connected().await?;
        assert!(client.is_silent().await);
        // Among those of the last publisher, whose broker is gone.
        let expected = [
            "ERROR MQTT broker refuses a value topic=\"forbidden\" reason=NotAuthorized",
            "WARN MQTT connection has been dropped error=closed by the broker: NotAuthorized",
        ];
        assert!(logs.lines().windows(2).any(|lines| lines == expected));
    }
    Ok(())
}

#[tokio::test]
async fn drops_a_value_at_once_if_the_broker_can_mean_nothing_else() -> Result<()> {
    const TOPIC_NAME_INVALID: u8 = 0x90;
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("invalid", "1", Retain::Retain);

    let mut client = broker.connected().await?;
    assert_eq!(text(&client.value().await?)?, "invalid=1");
    client.send_bytes(&[0xE0, 1, TOPIC_NAME_INVALID]).await?;

    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);
    let error = "ERROR MQTT broker refuses a value topic=\"invalid\" reason=TopicNameInvalid";
    assert!(logs.lines().iter().any(|line| line == error));
    Ok(())
}

/// EMQX closes the connection with this reason also when the login expires.
#[tokio::test]
async fn delivers_a_value_that_was_on_its_way_when_the_login_expired() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;

    for state in ["online", "driving", "online"] {
        publisher.publish("state", state, Retain::Retain);
        let mut client = broker.connected().await?;
        assert_eq!(text(&client.value().await?)?, format!("state={state}"));
        client.send_bytes(&[0xE0, 2, 0x87, 0]).await?;

        let mut client = broker.connected().await?;
        assert_eq!(client.acknowledged().await?, format!("state={state}"));
        assert!(client.is_silent().await);
    }
    assert!(!logs.lines().join("\n").contains("refuses a value"));
    Ok(())
}

/// EMQX can do this, see its setting `auto_subscribe`.
#[tokio::test]
async fn ignores_the_messages_of_a_broker_that_subscribes_it_to_topics() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.connected().await?;

    let message = |qos, pkid| {
        let mut message = Publish::new("teslamate/state", qos, "online", None);
        message.pkid = pkid;
        Packet::Publish(message)
    };
    client.send(message(QoS::AtMostOnce, 0)).await?;
    assert!(client.is_silent().await);

    client.send(message(QoS::AtLeastOnce, 7)).await?;
    let reply = Packet::PubAck(PubAck::new(7, None));
    assert_eq!(client.packet().await?, reply);

    client.send(message(QoS::ExactlyOnce, 8)).await?;
    let reply = Packet::PubRec(PubRec::new(8, None));
    assert_eq!(client.packet().await?, reply);
    client.send(Packet::PubRel(PubRel::new(8, None))).await?;
    let reply = Packet::PubComp(PubComp::new(8, None));
    assert_eq!(client.packet().await?, reply);

    // The ids of the broker have nothing to do with ours.
    publisher.publish("state", "online", Retain::Retain);
    let value = client.value().await?;
    client.send(message(QoS::AtLeastOnce, value.pkid)).await?;
    let reply = Packet::PubAck(PubAck::new(value.pkid, None));
    assert_eq!(client.packet().await?, reply);
    publisher.publish("state", "driving", Retain::Retain);
    assert!(client.is_silent().await);
    client.acknowledge(&value, PubAckReason::Success).await?;
    assert_eq!(client.acknowledged().await?, "state=driving");
    Ok(())
}

#[tokio::test]
async fn sends_no_more_values_than_the_broker_takes_before_an_answer() -> Result<()> {
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    let mut client = broker.client().await?;
    let properties = ConnAckProperties {
        receive_max: Some(2),
        ..no_properties()
    };
    client
        .answer(ConnectReturnCode::Success, Some(properties))
        .await?;

    for topic in ["a", "b", "c", "d", "e"] {
        publisher.publish(topic, "1", Retain::Retain);
    }
    let (a, b) = (client.value().await?, client.value().await?);
    assert_eq!((text(&a)?.as_str(), text(&b)?.as_str()), ("a=1", "b=1"));
    assert!(client.is_silent().await);

    // The answers may come in any order, and a refusal is one, too.
    client.acknowledge(&b, PubAckReason::Success).await?;
    let c = client.value().await?;
    assert_eq!(text(&c)?, "c=1");
    assert!(client.is_silent().await);
    client.acknowledge(&a, PubAckReason::NotAuthorized).await?;
    client.acknowledge(&c, PubAckReason::Success).await?;
    assert_eq!(client.acknowledged().await?, "d=1");
    assert_eq!(client.acknowledged().await?, "e=1");
    assert!(client.is_silent().await);
    Ok(())
}

#[tokio::test]
async fn uses_no_broker_without_qos_1_or_retained_messages() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("state", "online", Retain::Retain);

    for (max_qos, retain_available) in [(Some(0), None), (Some(0), None), (Some(1), Some(0))] {
        let mut client = broker.client().await?;
        let properties = ConnAckProperties {
            max_qos,
            retain_available,
            ..no_properties()
        };
        client
            .answer(ConnectReturnCode::Success, Some(properties))
            .await?;
        assert!(client.packet().await.is_err());
    }

    let mut client = broker.client().await?;
    let properties = ConnAckProperties {
        max_qos: Some(1),
        retain_available: Some(1),
        ..no_properties()
    };
    client
        .answer(ConnectReturnCode::Success, Some(properties))
        .await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    assert_eq!(
        logs.lines(),
        [
            "ERROR MQTT broker does not support what TeslaMate needs missing=\"QoS 1\"",
            "ERROR MQTT broker does not support what TeslaMate needs missing=\"retained messages\"",
            "INFO MQTT connection has been established",
        ]
    );
    Ok(())
}

#[tokio::test]
async fn drops_a_value_larger_than_the_broker_accepts() -> Result<()> {
    // The value fits exactly. Besides it, a packet has 8 bytes: 1 for the type,
    // 1 for its length, 3 for the topic, 2 for the packet id and 1 for no
    // properties. From a length of 128, which is a packet of 131 bytes, the
    // length takes 2 bytes, so no packet has 130.
    for (largest, fits) in [(100, 92), (129, 121), (130, 121), (131, 122)] {
        let (logs, _guard) = Logs::capture();
        let broker = Broker::start().await?;
        let publisher = broker.publisher()?;
        let mut client = broker.client().await?;
        let properties = ConnAckProperties {
            max_packet_size: Some(largest),
            ..no_properties()
        };
        client
            .answer(ConnectReturnCode::Success, Some(properties))
            .await?;

        publisher.publish("t", "x".repeat(fits + 1), Retain::Retain);
        assert!(client.is_silent().await);
        let value = "x".repeat(fits);
        publisher.publish("t", value.clone(), Retain::Retain);
        assert_eq!(client.acknowledged().await?, format!("t={value}"));

        let error = "ERROR MQTT value is larger than the broker accepts topic=\"t\"";
        assert!(logs.lines().iter().any(|line| line == error), "{largest}");
    }
    Ok(())
}

const fn no_properties() -> ConnAckProperties {
    ConnAckProperties {
        session_expiry_interval: None,
        receive_max: None,
        max_qos: None,
        retain_available: None,
        max_packet_size: None,
        assigned_client_identifier: None,
        topic_alias_max: None,
        reason_string: None,
        user_properties: Vec::new(),
        wildcard_subscription_available: None,
        subscription_identifiers_available: None,
        shared_subscription_available: None,
        server_keep_alive: None,
        response_information: None,
        server_reference: None,
        authentication_method: None,
        authentication_data: None,
    }
}

#[tokio::test]
async fn keeps_trying_when_the_broker_refuses_the_connection() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("state", "online", Retain::Retain);

    for code in [
        ConnectReturnCode::ServerBusy,
        ConnectReturnCode::NotAuthorized,
        ConnectReturnCode::NotAuthorized,
        ConnectReturnCode::NotAuthorized,
    ] {
        broker.client().await?.answer(code, None).await?;
    }
    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");

    assert_eq!(
        logs.lines(),
        [
            "WARN MQTT broker refuses the connection for now reason=ServerBusy",
            "ERROR MQTT broker refuses the connection reason=NotAuthorized",
            "INFO MQTT connection has been established",
        ]
    );
    Ok(())
}

#[tokio::test]
async fn says_that_the_broker_has_to_support_mqtt_5() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let publisher = broker.publisher()?;
    publisher.publish("state", "online", Retain::Retain);

    // MQTT 3.1.1, section 3.2: a CONNACK with the return code 1, unacceptable
    // protocol version, before the broker closes the connection.
    let mut old = broker.client().await?;
    old.send_bytes(&[0x20, 2, 0, 1]).await?;
    drop(old);
    // It may also just close it.
    drop(broker.client().await?);

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    assert_eq!(
        logs.lines(),
        [
            "ERROR MQTT broker does not support what TeslaMate needs missing=\"MQTT 5\"",
            "WARN MQTT connection failed; the broker has to support MQTT 5 \
             error=closed by the broker",
            "INFO MQTT connection has been established",
        ]
    );
    Ok(())
}

#[tokio::test]
async fn uses_only_the_address_family_that_is_configured() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let _publisher = start(Config {
        ipv6: true,
        ..broker.config()?
    })?;

    let warning = "WARN MQTT connection failed error=the broker has no IPv6 address, see MQTT_IPV6";
    assert_eq!(logs.first().await?, warning);
    Ok(())
}

/// The words of the Elixir app, see
/// `elixir/test/fixtures/contracts/mqtt_connection.json`.
#[tokio::test]
async fn logs_when_the_connection_is_made_and_lost() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let _publisher = broker.publisher()?;
    drop(broker.connected().await?);
    let mut client = broker.connected().await?;
    assert!(client.is_silent().await);

    let lines = logs.lines();
    assert_eq!(lines.len(), 3, "{lines:?}");
    assert_eq!(lines[0], "INFO MQTT connection has been established");
    assert!(lines[1].starts_with("WARN MQTT connection has been dropped error="));
    assert_eq!(lines[2], "INFO MQTT connection has been established");
    Ok(())
}

#[tokio::test]
async fn a_crash_ends_neither_the_program_nor_the_delivery() -> Result<()> {
    let (logs, _guard) = Logs::capture();
    let broker = Broker::start().await?;
    let options = options::from_config(broker.config()?)?;
    let outbox = Arc::new(Outbox::default());
    let publisher = Publisher {
        outbox: Arc::clone(&outbox),
    };
    publisher.publish("state", "online", Retain::Retain);

    // The first connection crashes while the value is in flight.
    let crashed = Arc::new(AtomicBool::new(false));
    let connect = {
        let outbox = Arc::clone(&outbox);
        move || {
            let (options, outbox) = (options.clone(), Arc::clone(&outbox));
            let crashed = Arc::clone(&crashed);
            async move {
                if !crashed.swap(true, Ordering::Relaxed) {
                    let (topic, _) = outbox.next().await;
                    assert_eq!(topic, "a bug");
                }
                connection::connect(options, outbox).await
            }
        }
    };
    tokio::spawn(connection::keep(connect, outbox, backoff()));

    let mut client = broker.connected().await?;
    assert_eq!(client.acknowledged().await?, "state=online");
    assert!(
        logs.lines()
            .first()
            .is_some_and(|line| line.starts_with("ERROR MQTT client crashed error="))
    );
    Ok(())
}

/// As in `elixir/test/fixtures/contracts/mqtt_connection.json`, apart from the
/// version of the protocol.
#[tokio::test]
async fn asks_for_a_connection_like_the_elixir_app() -> Result<()> {
    let broker = Broker::start().await?;
    let _publisher = start(broker.config()?)?;

    let (mut client, request, login) = Client::new(broker.stream().await?).await?;
    assert!(request.client_id.starts_with("TESLAMATE_"));
    assert_eq!(request.keep_alive, 60);
    assert!(request.clean_start);
    assert_eq!(login, None);
    client.answer(ConnectReturnCode::Success, None).await?;
    let id = request.client_id;
    drop(client);

    // The same client, so that the broker drops what is left of the last
    // connection.
    let (_, request, _) = Client::new(broker.stream().await?).await?;
    assert_eq!(request.client_id, id);
    Ok(())
}

#[tokio::test]
async fn logs_in_with_what_is_configured() -> Result<()> {
    for (username, password) in [
        (Some("user"), Some("pässword")),
        (Some("user"), None),
        (None, Some("pässword")),
    ] {
        let broker = Broker::start().await?;
        let _publisher = start(Config {
            username: username.map(str::to_owned),
            password: password.map(|password| password.to_owned().into()),
            ..broker.config()?
        })?;

        let (_, _, login) = Client::new(broker.stream().await?).await?;
        assert_eq!(
            login,
            Some(Login::new(
                username.unwrap_or_default(),
                password.unwrap_or_default()
            ))
        );
    }
    Ok(())
}

/// Encrypts like a broker whose certificate no client can even read.
fn tls(version: &'static SupportedProtocolVersion) -> Result<TlsAcceptor> {
    let key = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &SystemRandom::new())
        .map_err(|error| error.to_string())?;
    let key = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(key.as_ref()));
    let certificate = CertificateDer::from_slice(b"not a certificate");
    let certificate = CertifiedKey::new(vec![certificate], any_supported_type(&key)?);

    let config = ServerConfig::builder_with_provider(Arc::new(default_provider()))
        .with_protocol_versions(&[version])?
        .with_no_client_auth()
        .with_cert_resolver(Arc::new(SingleCertAndKey::from(certificate)));
    Ok(TlsAcceptor::from(Arc::new(config)))
}

#[tokio::test]
async fn accepts_an_invalid_certificate_if_told_to() -> Result<()> {
    for version in [&TLS12, &TLS13] {
        let broker = Broker::start().await?;
        let publisher = start(Config {
            tls: true,
            tls_accept_invalid_certs: true,
            ..broker.config()?
        })?;
        publisher.publish("state", "online", Retain::Retain);

        let stream = tls(version)?.accept(broker.stream().await?).await?;
        let (mut client, ..) = Client::new(stream).await?;
        client.answer(ConnectReturnCode::Success, None).await?;
        assert_eq!(client.acknowledged().await?, "state=online");
    }
    Ok(())
}

#[tokio::test]
async fn refuses_an_invalid_certificate_by_default() -> Result<()> {
    for version in [&TLS12, &TLS13] {
        let (logs, _guard) = Logs::capture();
        let broker = Broker::start().await?;
        let _publisher = start(Config {
            tls: true,
            username: Some("user".to_owned()),
            password: Some("secret".to_owned().into()),
            ..broker.config()?
        })?;

        // With TLS 1.3 the broker may learn of it only after the handshake.
        let accepted = tls(version)?.accept(broker.stream().await?).await;
        if let Ok(stream) = accepted {
            assert!(Client::new(stream).await.is_err());
        }

        let line = logs.first().await?;
        let warning = "WARN MQTT connection failed error=TLS: ";
        assert!(line.starts_with(warning), "{line}");
        assert!(line.contains("invalid peer certificate"), "{line}");
    }
    Ok(())
}
